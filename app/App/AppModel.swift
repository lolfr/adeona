// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — source de vérité de l'app (consigne d'interface du 30/11, §2 et §3).
// Tient les objets du moteur, les fait vivre même sans fenêtre ouverte (l'app est un agent de barre
// des menus), et expose UN état dérivé, `UIState`, que l'icône, le menu et la fenêtre lisent.

import Foundation
import AdeonaCore
import Network
import NetworkExtension
import ServiceManagement

@Observable
@MainActor
final class AppModel {
    let sysext = SystemExtensionActivator()
    let tunnel = TunnelController()
    let interfaces = InterfaceLister()
    let journal = Journal()
    let surveillance = TunnelSurveillance()
    let prefs = Preferences()
    /// Événements typés (bascule, panne, route, tunnel), conservés sur disque.
    let events = EventLog()
    /// Score des interfaces (F1) : sonde toutes les 30 s, affichage seul.
    let scorer = InterfaceScorer()
    /// Statistiques (F4, lot 1) : enregistre chaque tour dans le dépôt local.
    let stats = StatsRecorder()
    /// Localisation de panne (F8), étage « Mac seul ».
    let verdicts = VerdictWatcher()
    /// Canal MQTT vers les sondes (F8, lot 3), en lecture seule.
    let probeChannel = ProbeChannel()
    /// Notifications macOS (cadrage du 12/12) : bascules, relais, tunnel.
    @ObservationIgnored let notifier = Notifier()
    /// Rafale du retour express en cours (une seule à la fois).
    @ObservationIgnored private var expressTask: Task<Void, Never>?
    /// Vrai pendant la question posée par la rafale : son retour est dit « express » (T7), une
    /// seule ligne d'événement au lieu de deux.
    @ObservationIgnored private var expressAsking = false
    /// Dernier coût du Wi-Fi écrit au journal (`nil` : rien d'écrit pour le Wi-Fi connecté).
    @ObservationIgnored private var wifiCostLogged: Bool?
    /// Dernier verdict vu, pour annoncer le retour du relais.
    @ObservationIgnored private var lastVerdictPlace: Verdict.Place = .none
    /// Test de débit (F6, lot 1) : un seul à la fois.
    @ObservationIgnored private let speedtestRunner = SpeedtestRunner()
    /// Test en cours : le service mesuré et l'étape ; `nil` hors test.
    private(set) var speedtestRunning: (service: String, phase: String)?
    /// Dernier test fini dans cette session, pour la ligne de résultat.
    private(set) var lastSpeedtest: SpeedtestResult?
    /// Sonde de la bascule du trafic direct (connexion TCP par une interface donnée).
    @ObservationIgnored private let reach = NWReachProbe()
    /// Services réseau de macOS, dans leur ordre (rafraîchis à chaque tour).
    private(set) var networkServices: [NetworkService] = []
    /// Confirmateur « Trafic direct » ouvert dans le menu ; `nil` = fermé.
    var directConfirm: DirectConfirm?

    struct DirectConfirm: Equatable {
        var targetIndex: UInt32?
        /// État de la case « Tunnel ».
        var moveTunnel: Bool
        /// Étape en cours ; `nil` hors exécution.
        var phase: DirectPhase?
        /// Le tunnel bascule dans l'opération en cours (fige la liste des étapes affichées).
        var tunnelMoves = false
        /// Résultat, affiché 3 s avant la fermeture.
        var result: LineText?
        var isRunning: Bool { phase != nil }
    }

    /// Lance un test de débit (CDC F6, cadrage du 12/12). Manuel seulement ; la confirmation d'un
    /// lien au forfait est demandée par la page, avant l'appel.
    /// Cloudflare et Netflix : lié à `info`, en direct. Tunnel : `info` est l'interface qui PORTE le
    /// tunnel (pour le plafond du forfait et le nom), la connexion suit la route du hub.
    func runSpeedtest(_ info: InterfaceInfo, nature: SpeedtestNature) async {
        guard speedtestRunning == nil else { return }
        let plan = SpeedtestPlan.for(info.kind)
        let label = "\(nature.label) · \(info.displayName)"
        speedtestRunning = (label, String(localized: "Préparation…"))
        journal.log("débit : test \(nature.label) lancé par \(info.displayName) (\(info.name))"
                    + (nature == .tunnelPath ? ", par le tunnel" : ", en direct")
                    + " · plafond \(SpeedtestText.megabytes(plan.capBytes)) par sens")
        let result = await speedtestRunner.run(nature: nature, interfaceName: nature == .tunnelPath ? nil : info.name,
                                               service: info.displayName, kind: info.kind, plan: plan,
                                               hub: SiteProfileStore.shared.profile.hub?.speedtest) { [weak self] phase in
            Task { @MainActor [weak self] in
                guard let self, self.speedtestRunning != nil else { return }
                self.speedtestRunning = (label, phase)
                if phase.hasPrefix(SpeedtestRunner.netflixServersPrefix) { self.journal.log("débit : \(phase)") }
            }
        }
        speedtestRunning = nil
        lastSpeedtest = result
        stats.record(result)
        journal.log("débit : \(nature.label) · \(info.displayName) · \(SpeedtestText.summary(result, hubCeilingMbps: hubCeilingMbps)) · \(SpeedtestText.consumed(result))"
                    + (result.failure.map { " · \($0)" } ?? ""))
    }

    /// Page de la fenêtre à afficher (« Ouvrir Adeona » → Aperçu, « Réglages… » → Réglages).
    var mainPage: MainPage = .overview
    /// L'extension chargée n'a pas le numéro de version de l'app (D4 du 08/12) ; `nil` = accord, ou
    /// pas encore de réponse. Angle mort du 30/11 au 08/12 : une extension restée en version 7.
    private(set) var extensionMismatch: String?
    /// Lignes d'alerte de l'Aperçu et du menu (cadrage F8, V7) : le verdict quand quelque chose ne
    /// va pas, un retour refusé de moins de 10 minutes (D7), sinon l'avis « connexion de secours »
    /// après un repli automatique (12/12). Vide quand tout va bien.
    var troubleLines: [LineText] {
        var lines: [LineText] = []
        // L'extension : un rappel qu'on ne peut pas manquer, dans le menu comme dans l'Aperçu.
        if sysext.state == .needsUserApproval {
            lines.append(LineText(String(localized: "⚠ Extension en attente : l'autoriser dans Réglages Système › Général › Ouverture et extensions."), .warning))
        } else if let mismatch = extensionMismatch {
            lines.append(LineText("⚠ \(mismatch).", .warning))
        }
        if let line = VerdictText.line(verdicts.verdict) { lines.append(line) }
        if surveillance.mode == .follow, surveillance.health == .healthy, let carrier = tunnel.lastStatus?.boundIfIndex,
           let waiting = prefs.fallbackOrder.waitingForPortal(interfaces.infos, carrier: carrier, blocked: surveillance.portalBlocked) {
            // Portail à passer, tunnel sain ailleurs : dire quoi faire.
            lines.append(VerdictText.portalReturn(targetName: waiting.displayName, carrierName: interfaceName(carrier)))
        } else if let refused = surveillance.refusedReturn, Date().timeIntervalSince(refused.at) < 600,
           let carrier = tunnel.lastStatus?.boundIfIndex, carrier != refused.target,
           let name = interfaceName(refused.target) {
            lines.append(VerdictText.refusedReturn(targetName: name, carrierName: interfaceName(carrier)))
        } else if surveillance.mode == .follow, let backup = surveillance.backup,
                  tunnel.lastStatus?.boundIfIndex == backup.carrier {
            // Repli automatique pas encore défait (demande du 12/12) : dire comment on en revient.
            let info = interfaces.infos.first { $0.index == backup.carrier }
            lines.append(PlainText.backupNotice(carrierName: info?.displayName, metered: info?.kind.isMetered ?? false))
        }
        return lines
    }

    /// Mode Voyage, vu de l'app (cadrage du 10/12).
    private(set) var voyagePhase: VoyagePhase = .off
    /// Dernier essai d'allumage (portail ou extension) : les nouveaux essais sont espacés de 15 s.
    @ObservationIgnored private var voyageLastTry: Date?
    @ObservationIgnored private var voyageBusy = false

    /// Interrupteur « Tout par le tunnel ».
    func setVoyage(_ wanted: Bool) {
        tunnel.setVoyageWanted(wanted)
        voyageLastTry = nil
        if !wanted { forgetHomeExit() }
        Task { await reconcileVoyage() }
    }

    // MARK: Sortie du mode Voyage

    /// Surveillance de la sortie Maison (N2) : repli d'office sur le relais, retour proposé.
    private(set) var homeExitWatch = HomeExitWatch()
    /// Prochain essai de la surveillance, et essai en cours.
    @ObservationIgnored private var homeExitNextCheck: Date?
    @ObservationIgnored private var homeExitChecking = false
    /// Dernier essai d'application d'une sortie : les nouveaux essais sont espacés de 15 s.
    @ObservationIgnored private var voyageExitLastTry: Date?

    /// Le profil permet la sortie Maison (`[Hub] HomeExitAddress`).
    var homeExitAvailable: Bool { SiteProfileStore.shared.profile.hub?.hasHomeExit == true }

    /// Un repli d'office sur le relais est en cours, ou son retour vient d'être proposé.
    var homeExitFellBack: Bool {
        switch homeExitWatch.state {
        case .fellBack, .offered: return true
        case .idle, .watching: return false
        }
    }

    /// Ligne sous le sélecteur de sortie du menu.
    var voyageExitLine: LineText {
        VoyageText.exitLine(wanted: tunnel.voyageExit, applied: voyagePhase == .active ? tunnel.voyageExitApplied : nil,
                            fellBack: homeExitFellBack, homeName: homeName)
    }

    /// Sélecteur « Sortie : Relais | Maison » du menu, ou le bouton de la notification (N2).
    func setVoyageExit(_ exit: VoyageExit) {
        tunnel.setVoyageExit(exit, reason: "choisie par l'utilisateur")
        // Un nouveau choix oublie le repli précédent ; la surveillance repart quand la sortie Maison
        // sera en service.
        forgetHomeExit()
        voyageExitLastTry = nil
        Task { await reconcileVoyage() }
    }

    private func forgetHomeExit() {
        homeExitWatch.reset()
        homeExitNextCheck = nil
        notifier.dismiss(.homeExit)
    }

    /// Toutes les 2 s, mode allumé : la surveillance de la sortie Maison, un essai toutes les 30 s.
    /// Sortie Maison en service : Internet est-il joignable PAR le tunnel (la page d'Apple, comme
    /// le portail) ? Après un repli : la maison répond-elle (son serveur, joint par le tunnel) ?
    private func checkHomeExit() {
        guard voyagePhase == .active, !homeExitChecking else { return }
        let profile = SiteProfileStore.shared.profile
        let homeTarget = (profile.home?.broker ?? profile.probes?.broker).map { PublicTarget(host: $0.host, port: $0.port) }
        let internetTurn: Bool
        switch homeExitWatch.state {
        case .watching:
            guard tunnel.voyageExitApplied == .home else { return }
            internetTurn = true
        case .fellBack:
            guard homeTarget != nil else { return }
            internetTurn = false
        case .idle, .offered:
            return
        }
        if let next = homeExitNextCheck, Date() < next { return }
        homeExitNextCheck = Date().addingTimeInterval(HomeExitWatch.interval)
        homeExitChecking = true
        Task { [weak self] in
            guard let self else { return }
            defer { self.homeExitChecking = false }
            if internetTurn {
                let blocked = await PortalCheck.blocked()
                let action = self.homeExitWatch.internetCheck(ok: blocked == nil, tunnelAnswers: self.tunnelAnswers)
                if let blocked, case .watching(let failures) = self.homeExitWatch.state, failures > 0 {
                    self.journal.log("voyage : sortie Maison, Internet sans réponse (\(failures)/\(HomeExitWatch.failuresBeforeFallback)) · \(blocked.logged)")
                }
                if action == .fallBack { self.homeExitFellSilent() }
            } else if let homeTarget {
                let answered = await self.reach.reach(homeTarget, through: nil, timeout: .seconds(5)) != nil
                if self.homeExitWatch.homeCheck(ok: answered) == .offerReturn {
                    self.journal.log("voyage : \(self.homeName) répond de nouveau (\(HomeExitWatch.successesBeforeOffer) fois) · retour proposé, pas fait d'office")
                    self.notifier.submit(NoticeText.homeExitBack(homeName: self.homeName), enabled: self.prefs.notifications)
                }
            }
        }
    }

    /// N2 : la maison ne fait plus sortir Internet, alors que le tunnel répond. Retour d'office au
    /// relais : Internet continue de passer, au prix d'une coupure des connexions ouvertes.
    private func homeExitFellSilent() {
        journal.log("voyage : sortie Maison sans Internet \(HomeExitWatch.failuresBeforeFallback) fois de suite, tunnel en service · retour au relais")
        tunnel.setVoyageExit(.relay, reason: "\(homeName) ne répond plus")
        voyageExitLastTry = nil
        notifier.submit(NoticeText.homeExitDown(homeName: homeName), enabled: prefs.notifications)
        events.add(AppEvent(date: Date(), kind: .route, severity: .warning,
                            text: "Mode Voyage : la maison ne répond plus, sortie par le relais"))
        Task { await reconcileVoyage() }
    }

    /// Fait converger l'extension vers l'état demandé. Allumer exige un tunnel monté, hors du réseau de
    /// la maison, et un portail passé (T5) ; éteindre ne demande rien.
    private func reconcileVoyage() async {
        guard !voyageBusy else { return }
        voyageBusy = true
        defer { voyageBusy = false }
        let wanted = tunnel.voyageWanted
        guard tunnelPhase == .up else {
            voyagePhase = wanted ? .waitingTunnel : .off
            return
        }
        if !wanted {
            // Une attente de la décision maison s'annule aussi : l'extension allumerait sinon seule.
            if tunnel.voyageOn == true || tunnel.voyagePending, let error = await tunnel.sendVoyage(false) {
                voyagePhase = .failed(String(localized: "extinction : \(error)"))
                return
            }
            voyagePhase = .off
            return
        }
        if tunnel.homeRecognized == true {
            // Suspendu à la maison : la sortie Maison était un choix de séance, elle ne survit pas.
            if tunnel.voyageExit == .home { tunnel.setVoyageExit(.relay, reason: "réseau de la maison reconnu") }
            if homeExitWatch.state != .idle { forgetHomeExit() }
            voyagePhase = .suspendedAtHome
            return
        }
        if tunnel.voyageOn == true {
            if voyagePhase == .waitingHome {
                events.add(AppEvent(date: Date(), kind: .route, severity: .warning, text: "Mode Voyage allumé : tout le trafic par le hub"))
            }
            voyagePhase = .active
            await reconcileVoyageExit()
            return
        }
        // Montage du tunnel : l'extension attend sa première décision « maison ou pas ».
        if tunnel.voyagePending {
            voyagePhase = .waitingHome
            return
        }
        if let last = voyageLastTry, Date().timeIntervalSince(last) < 15 { return }
        voyageLastTry = Date()
        voyagePhase = .checkingPortal
        if let blocked = await PortalCheck.blocked() {
            journal.log("voyage : portail non passé (\(blocked.logged)), nouvel essai dans 15 s")
            voyagePhase = .waitingPortal(blocked.shown)
            return
        }
        guard tunnel.voyageWanted else { voyagePhase = .off; return }
        if let error = await tunnel.sendVoyage(true) {
            voyagePhase = .failed(error)
            return
        }
        voyagePhase = tunnel.voyageOn == true ? .active
            : tunnel.voyagePending ? .waitingHome : .failed(String(localized: "l'extension ne l'a pas appliqué"))
        if voyagePhase == .active {
            events.add(AppEvent(date: Date(), kind: .route, severity: .warning, text: "Mode Voyage allumé : tout le trafic par le hub"))
            if tunnel.voyageExitApplied == .home { homeExitWatch.homeExitApplied() }
        }
    }

    /// Mode allumé : fait converger la sortie en service vers la sortie voulue (N1). Un refus de
    /// l'extension (profil sans sortie Maison) ramène la sortie voulue à celle en service.
    private func reconcileVoyageExit() async {
        let wanted = tunnel.voyageExit
        let applied = tunnel.voyageExitApplied ?? .relay
        guard wanted != applied else {
            if applied == .home, homeExitWatch.state == .idle { homeExitWatch.homeExitApplied() }
            return
        }
        if let last = voyageExitLastTry, Date().timeIntervalSince(last) < 15 { return }
        voyageExitLastTry = Date()
        if let error = await tunnel.sendVoyage(true) {
            journal.log("voyage : sortie \(wanted == .home ? "Maison" : "Relais") refusée (\(error))")
            tunnel.setVoyageExit(applied, reason: "refusée par l'extension")
            return
        }
        guard tunnel.voyageExitApplied == wanted else { return }
        if wanted == .home { homeExitWatch.homeExitApplied(); homeExitNextCheck = nil }
        events.add(AppEvent(date: Date(), kind: .route, severity: wanted == .home ? .warning : .good,
                            text: wanted == .home ? "Mode Voyage : sortie par la maison" : "Mode Voyage : sortie par le relais"))
    }

    /// Résultat de la dernière bascule lancée du menu, affiché 3 s sur la ligne de sa cible (§5.4).
    private(set) var switchResult: SwitchResultLine?

    struct SwitchResultLine: Equatable {
        var target: UInt32
        var line: LineText
    }

    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    /// `nil` avant le premier tour : un tunnel déjà monté au lancement n'est pas un événement.
    @ObservationIgnored private var tunnelWasUp: Bool?
    /// La surveillance démarre UNE fois par montée du tunnel : le banc d'essai peut ensuite
    /// l'arrêter à la main sans qu'elle redémarre au tour suivant.
    @ObservationIgnored private var surveillanceArmed = true

    init() {
        // L'app n'a pas forcément de fenêtre : le démarrage ne peut pas dépendre d'une vue.
        Task { await self.bootstrap() }
    }

    /// État dérivé, GARDÉ (allègement du 15/12) : calculé une fois quand une de ses sources change,
    /// publié seulement s'il diffère. Avant, chaque vue le recalculait à chaque lecture, et
    /// `tunnel.lastStatus`, réécrit toutes les 2 s (compteurs d'octets), redessinait tout ce qui le
    /// lisait : 3,7 % d'un cœur fenêtres fermées. Avant le premier calcul suivi, lu en direct.
    var state: UIState { storedState ?? deriveState() }
    private var storedState: UIState?

    /// Ce que montre l'icône de la barre des menus, et rien de plus : elle vit en permanence, elle ne
    /// doit se redessiner que si son dessin change (pas à chaque mesure du RTT).
    private(set) var menuBarLabel: MenuBarLabelState?

    /// Recalcule l'état, puis se réabonne à ses sources (Observation ne prévient qu'une fois).
    private func trackState() {
        let fresh = withObservationTracking { deriveState() } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.trackState() }
        }
        if fresh != storedState { storedState = fresh }
        trackLabel()
    }

    private func trackLabel() {
        let label = withObservationTracking { MenuBarLabelState(state: state, prefs: prefs) } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.trackLabel() }
        }
        if label != menuBarLabel { menuBarLabel = label }
    }

    private func deriveState() -> UIState {
        UIState.derive(UIInputs(
            interfaces: interfaces.infos,
            order: prefs.fallbackOrder,
            tunnel: tunnelPhase,
            carrierIndex: tunnel.lastStatus?.boundIfIndex ?? 0,
            health: surveillance.health,
            switchPhase: tunnel.switchPhase,
            switchTarget: tunnel.switchTarget,
            directName: interfaces.primaryInterfaceName,
            rttMs: surveillance.lastRttMs,
            metrics: scorer.snapshot(carrier: tunnelAnswers ? tunnel.lastStatus?.boundIfIndex : nil,
                                     tunnelRttMs: tunnelAnswers ? surveillance.lastRttMs : nil)
        ))
    }

    /// Le tunnel est monté et la surveillance le voit répondre : seul cas où le garde-fou
    /// « ICMP filtré » (cadrage F1, T6) relève le score de l'interface porteuse.
    private var tunnelAnswers: Bool {
        guard tunnelPhase == .up else { return false }
        if case .healthy = surveillance.health { return true }
        if case .suspect = surveillance.health { return true }
        return false
    }

    var tunnelPhase: TunnelPhase {
        switch tunnel.status {
        case .connected, .reasserting: return .up
        case .connecting: return .connecting
        default: return .off
        }
    }

    // MARK: - Lectures pour le menu

    var routing: HubRouting {
        switch tunnel.routeMode {
        case .automatic: return .automatic
        case .alwaysHub: return .always
        case .neverHub: return .never
        }
    }

    /// Nom affiché du hub : le réglage, sinon l'hôte de l'endpoint (§5.3).
    /// Identifiant du site de la maison dans les sujets des sondes (`[Probes] HomeSite`).
    var probeHomeSite: String { SiteProfileStore.shared.profile.probes?.homeSite ?? ProbeTargets.defaultHomeSite }

    /// Nom affiché de la maison (réglage du 16/12, décision T6) : « Maison » tant qu'il est vide.
    var homeName: String {
        let name = prefs.homeName.trimmingCharacters(in: .whitespacesAndNewlines)
        // Défaut traduit (I8) : « Maison », « Home » en anglais ; le réglage de l'utilisateur prime.
        return name.isEmpty ? String(localized: "Maison") : name
    }

    var hubName: String {
        if !prefs.hubName.isEmpty { return prefs.hubName }
        return WgQuickFacts(config: tunnel.wgQuickConfig)?.endpoint.host ?? "hub"
    }

    /// Secondes écoulées depuis le dernier écho reçu par le tunnel, si la surveillance tourne.
    var mutedSeconds: Int? {
        surveillance.lastEchoAt.map { max(0, Int(Date().timeIntervalSince($0))) }
    }

    /// Première interface de repli (tunnel dégradé, mode Manuel ou Verrouillé : bouton du §5.6).
    var firstFallback: InterfaceInfo? {
        let infos = interfaces.infos
        let index = prefs.fallbackOrder.candidates(infos, excluding: tunnel.lastStatus?.boundIfIndex ?? 0).first
        return infos.first { $0.index == index }
    }

    func interfaceName(_ index: UInt32?) -> String? {
        guard let index, index != 0 else { return nil }
        return interfaces.infos.first { $0.index == index }?.displayName
    }

    // MARK: - Trafic direct (consigne §5.7, cadrage du 01/12)

    /// Interfaces vers lesquelles le trafic direct peut basculer : utilisables, pas déjà principales,
    /// et connues de macOS comme service réseau (c'est le service qu'on met en tête).
    var directCandidates: [UIState.Row] {
        state.rows.filter { row in row.info.isUsable && !row.isDirect && service(for: row.info.name) != nil }
    }

    func service(for bsdName: String) -> NetworkService? {
        networkServices.first { $0.bsdName == bsdName && $0.enabled }
    }

    /// Le trafic direct quitterait-il le réseau de la maison (donc le Pi-hole) ?
    func leavesHome(target: InterfaceInfo) -> Bool {
        func addresses(_ name: String?) -> [String] { interfaces.interfaces.first { $0.name == name }?.ipv4 ?? [] }
        return DirectText.leavesHome(currentIPv4: addresses(interfaces.primaryInterfaceName),
                                     targetIPv4: addresses(target.name), homeSubnet: SiteProfileStore.shared.profile.home?.subnet)
    }

    func openDirectConfirm() {
        networkServices = ServiceOrder.current()
        directConfirm = DirectConfirm(targetIndex: directCandidates.first?.info.index,
                                      moveTunnel: DirectText.tunnelCheckedByDefault(mode: surveillance.mode))
    }

    func cancelDirectConfirm() {
        guard directConfirm?.isRunning != true else { return }
        directConfirm = nil
    }

    /// Bascule gardée du trafic direct, lancée par « Basculer le trafic direct ». Jamais autrement.
    func runDirectSwitch() async {
        let current = state
        guard let confirm = directConfirm, !confirm.isRunning,
              let target = directCandidates.first(where: { $0.info.index == confirm.targetIndex })?.info,
              let service = service(for: target.name) else { return }
        let origin = current.direct
        let choice = DirectText.tunnelChoice(tunnel: current.tunnel, carrier: current.carrier, target: target, checked: confirm.moveTunnel)
        let move: DirectRequest.TunnelMove? = choice.willMove
            ? .init(target: target.index, previous: tunnel.lastStatus?.boundIfIndex ?? 0) : nil
        let switcher = move == nil ? nil : DirectTunnelSwitcher(tunnel: tunnel, lister: interfaces, journal: journal, surveillance: surveillance)
        let guardian = DirectSwitching.makeGuard(reach: reach, tunnel: switcher, journal: journal)

        directConfirm?.tunnelMoves = move != nil
        directConfirm?.phase = .preflight
        if move != nil { surveillance.noteManualChoice() }
        let request = DirectRequest(serviceID: service.id, interfaceName: target.name, tunnel: move)
        var report = await guardian.switchTo(request) { [weak self] phase in
            self?.directConfirm?.phase = phase
        }
        // Essai du 02/12 au soir : iPhone tout juste branché, refus au pré-vol (« aucune cible
        // publique ne répond ») puis succès 20 s plus tard. Ce refus-là est retenté UNE fois après
        // 5 s ; rien n'a encore été modifié à ce stade, l'ordre des services est intact.
        if report.outcome == .refused, report.reason.contains("aucune cible publique ne répond") {
            journal.log("trafic direct → \(target.name) : interface peut-être pas encore prête, nouvel essai dans 5 s")
            try? await Task.sleep(for: .seconds(5))
            report = await guardian.switchTo(request) { [weak self] phase in
                self?.directConfirm?.phase = phase
            }
        }
        interfaces.refresh()
        networkServices = ServiceOrder.current()
        events.add(.directSwitched(report, targetName: target.displayName, originName: origin?.displayName, at: Date()))
        let shown = DirectText.result(report, targetName: target.displayName, originName: origin?.displayName)
        directConfirm?.phase = nil
        directConfirm?.result = shown
        // Le résultat reste 3 s, puis le confirmateur se ferme.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            if self?.directConfirm?.result == shown { self?.directConfirm = nil }
        }
    }

    // MARK: - Commandes du menu

    /// Interrupteur du tunnel : monte sur la dernière porteuse si elle est utilisable, sinon sur la
    /// première utilisable de l'ordre de repli (§5.3).
    func setTunnel(_ on: Bool) {
        guard on else { tunnel.stop(); return }
        let start = MenuText.startupInterface(lastCarrierName: prefs.lastCarrierName,
                                              interfaces: interfaces.infos, order: prefs.fallbackOrder)
        tunnel.start(initialInterfaceIndex: start?.index)
    }

    /// « Activer » l'extension système. Quand macOS la remplace par une version plus récente, il
    /// coupe le tunnel et rien ne le remontait (D4, trois fois le 08/12). S'il était monté et qu'il
    /// tombe dans les 15 s qui suivent, il est remonté une fois, sur la dernière porteuse connue.
    func activateExtension(force: Bool = true) async {
        let wasRunning = tunnel.isRunning
        await sysext.activate(force: force)
        guard wasRunning else { return }
        for _ in 0..<15 {
            if tunnel.status == .disconnected {
                journal.log("extension : tunnel coupé par le remplacement de l'extension, remonté")
                setTunnel(true)
                return
            }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    /// Compare le numéro de version de l'extension qui répond à celui de l'app.
    private func checkExtensionBuild() {
        guard let status = tunnel.lastStatus else { return }
        let mine = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        // Deux textes : l'avis affiché, traduit, et la ligne du journal, en français (I4).
        var mismatch: String?
        var logged: String?
        if status.extensionBuild != mine {
            if let theirs = status.extensionBuild {
                mismatch = String(localized: "Extension chargée : version \(theirs) · app : version \(mine) · « Activer » dans Réglages › Avancé")
                logged = "Extension chargée : version \(theirs) · app : version \(mine) · « Activer » dans Réglages › Avancé"
            } else {
                mismatch = String(localized: "Extension chargée : une version antérieure à la 10 · app : version \(mine) · « Activer » dans Réglages › Avancé")
                logged = "Extension chargée : une version antérieure à la 10 · app : version \(mine) · « Activer » dans Réglages › Avancé"
            }
        }
        guard mismatch != extensionMismatch else { return }
        extensionMismatch = mismatch
        journal.log(logged.map { "extension : ÉCART DE VERSION — \($0)" } ?? "extension : même version que l'app (\(mine))")
    }

    func setRouting(_ routing: HubRouting) async {
        switch routing {
        case .automatic: await tunnel.setRouteMode(.automatic)
        case .always: await tunnel.setRouteMode(.alwaysHub)
        case .never: await tunnel.setRouteMode(.neverHub)
        }
    }

    /// Bascule gardée du tunnel vers une interface, sans confirmation (décision du 30/11).
    func switchTunnel(to index: UInt32) async {
        guard tunnel.switchPhase == nil, let target = interfaces.interfaces.first(where: { $0.index == index }) else { return }
        let previousName = state.carrier?.displayName
        switchResult = nil
        surveillance.noteManualChoice()
        guard var report = await GuardedSwitch.run(to: target, tunnel: tunnel, journal: journal, surveillance: surveillance) else { return }
        // Terrain du 02/12 (T5) : un iPhone tout juste branché ne répond pas avant une vingtaine de
        // secondes. Sur un clic, un refus « échos sans réponse » est retenté UNE fois après 3 s avant
        // d'être affiché. Le repli automatique, lui, ne retente pas : il doit rester rapide.
        if report.outcome == .refused, report.reason.contains("échos sans réponse") {
            journal.log("bascule → \(index) : interface peut-être pas encore prête, nouvel essai dans 3 s")
            try? await Task.sleep(for: .seconds(3))
            if let second = await GuardedSwitch.run(to: target, tunnel: tunnel, journal: journal, surveillance: surveillance) {
                report = second
            }
        }
        let shown = SwitchResultLine(target: index, line: MenuText.switchResult(report, previousName: previousName))
        switchResult = shown
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            if self?.switchResult == shown { self?.switchResult = nil }
        }
    }

    /// Plafond connu du chemin tunnel (`[Hub] SpeedtestCeiling`), pour les textes du débit.
    var hubCeilingMbps: Int? { SiteProfileStore.shared.profile.hub?.speedtestCeilingMbps }

    // MARK: - Vie de l'app

    private func bootstrap() async {
        trackState()
        tunnel.journal = journal
        sysext.journal = journal
        surveillance.fallbackOrder = prefs.fallbackOrder
        interfaces.mobileSubnets = prefs.mobileSubnets
        surveillance.cleanRounds = { [weak self] in self?.scorer.cleanRounds(for: $0) ?? 0 }
        surveillance.nextRoundIn = { [weak self] in self?.scorer.nextRoundIn() }
        surveillance.isMetered = { [weak self] in self?.isMetered($0) ?? false }
        // « Mode au lancement » (§6.4) : le dernier utilisé (mémorisé par la surveillance), ou un mode imposé.
        if let imposed = MonitorMode(rawValue: prefs.startupMode) { surveillance.mode = imposed }
        logRenameFromNetHealth()
        registerLoginItemOnce()
        notifier.start(journal: journal, enabled: prefs.notifications)
        notifier.onReturnNow = { [weak self] in Task { await self?.returnNow() } }
        notifier.homeExitLabel = { [weak self] in NoticeText.homeExitLabel(homeName: self?.homeName ?? String(localized: "Maison")) }
        notifier.onHomeExit = { [weak self] in
            self?.journal.log("notification : « Sortir par la maison » touché")
            self?.setVoyageExit(.home)
        }
        wireEvents()
        wireStats()
        verdicts.probes = { [weak self] in self?.probeChannel.sight ?? .unread }
        // Profil de site (T4) : lu AVANT tout ce qui en dépend, puis suivi.
        let site = SiteProfileStore.shared
        site.start(journal: journal)
        probeChannel.start(journal: journal, settings: site.profile.probes)
        await recoverInterruptedDirectSwitch()
        await tunnel.load()
        await tunnel.applySiteProfile(site.profile)
        // Au lancement, l'extension est vérifiée d'elle-même (demande du 16/12) : remplacée si sa
        // version diffère de celle de l'app (le tunnel est remonté), gardée sinon. Avant, il fallait
        // penser à cliquer « Activer » après chaque installation.
        Task { await self.activateExtension(force: false) }
        site.onChange = { [weak self] profile in
            guard let self else { return }
            self.probeChannel.reconfigure(profile.probes)
            Task { await self.tunnel.applySiteProfile(profile) }
        }
        interfaces.refresh()
        // Score des interfaces : l'endpoint du hub est relu à chaque tour (la configuration peut changer).
        scorer.start(interfaces: { [weak self] in self?.interfaces.infos ?? [] },
                     host: { [weak self] in (self?.tunnel.wgQuickConfig).flatMap { WgQuickFacts(config: $0)?.endpoint.host } })

        // Un changement de réseau rafraîchit tout de suite la liste (interface branchée, Wi-Fi coupé).
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] _ in
            Task { @MainActor in
                self?.interfaces.refresh()
                self?.interfacesSeen()
            }
        }
        monitor.start(queue: .global(qos: .utility))
        pathMonitor = monitor

        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.tick()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    /// Une bascule du trafic direct interrompue (app arrêtée avant la fin de la vérification) laisse
    /// l'ordre précédent noté sur disque : on le restaure, et on le dit (cadrage du 01/12, T4).
    private func recoverInterruptedDirectSwitch() async {
        let guardian = DirectSwitching.makeGuard(reach: NWReachProbe(), tunnel: nil, journal: journal)
        switch await guardian.recoverInterrupted() {
        case .success(nil):
            break
        case .success:
            events.add(AppEvent(date: Date(), kind: .route, severity: .warning,
                                text: "Ordre des services restauré après une bascule du trafic direct interrompue"))
        case .failure(let error):
            journal.log("trafic direct : ordre précédent non restauré (\(error.message)) — à remettre dans Réglages Système › Réseau")
            events.add(AppEvent(date: Date(), kind: .route, severity: .bad,
                                text: "Ordre des services non restauré après une bascule interrompue · \(error.message)"))
        }
    }

    /// Branche les sources d'événements typés : bascules gardées, surveillance, routes du split.
    private func wireEvents() {
        tunnel.onSwitch = { [weak self] report in
            guard let self else { return }
            self.events.add(.switched(report, fromName: self.interfaceName(report.previous),
                                      toName: self.interfaceName(report.target), at: Date()))
        }
        tunnel.onRoute = { [weak self] splitOn, reason in
            self?.events.add(.routeChanged(splitOn: splitOn, reason: reason, at: Date()))
        }
        surveillance.onMonitorEvent = { [weak self] event in
            guard let self else { return }
            self.notify(event)
            // Portail passé pendant que le tunnel tient ailleurs (iPhone) : retour express vers lui.
            // Tunnel en panne, la surveillance y bascule elle-même.
            if case .portal(let index, true) = event, self.surveillance.health != .degraded,
               let info = self.interfaces.infos.first(where: { $0.index == index }) {
                self.journal.log("retour express : portail de « \(info.displayName) » passé")
                self.startExpress(appeared: [info])
            }
            if self.expressAsking, case .returned(_, .committed) = event { return }
            guard let typed = AppEvent.monitored(event, interfaceName: { self.interfaceName($0) }, at: Date()) else { return }
            self.events.add(typed)
        }
        verdicts.onChange = { [weak self] verdict in
            guard let self else { return }
            if verdict.place == .hub {
                self.notifier.submit(NoticeText.relayDown(), enabled: self.prefs.notifications)
            } else if self.lastVerdictPlace == .hub {
                self.notifier.submit(NoticeText.relayBack(), enabled: self.prefs.notifications)
            }
            self.lastVerdictPlace = verdict.place
        }
        // Ce que l'extension a fait app fermée, relevé au premier battement, à son heure réelle.
        surveillance.onRelayEvent = { [weak self] event in self?.events.add(event) }
    }

    /// Statistiques : un tour de la sonde du score = une ligne par interface et une pour le tunnel
    /// (les échos de la surveillance reçus depuis le tour précédent).
    private func wireStats() {
        stats.open(journal: journal)
        surveillance.onEcho = { [weak self] rtt in
            self?.stats.noteTunnelEcho(rtt)
            self?.verdicts.noteTunnelEcho(rtt)
        }
        scorer.onRound = { [weak self] interfaces, rounds in
            guard let self else { return }
            let current = self.state
            let route: StatsRoute? = self.tunnel.splitRoutes.map { $0 ? .hub : .direct }
            var scores: [UInt32: Int] = [:]
            for row in current.rows { scores[row.info.index] = row.score }
            self.stats.record(interfaces: interfaces, rounds: rounds,
                              carrierIndex: current.carrier?.index, scores: scores,
                              carrierService: current.carrier?.displayName, route: route)
            // Verdict (F8) : mêmes tours, plus une cible publique et un service de la maison.
            let carrier = current.carrier?.index
            let tunnelRunning = self.tunnel.isRunning
            Task { [weak self] in
                guard let self else { return }
                await self.verdicts.round(carrierIndex: carrier, carrierRound: carrier.flatMap { rounds[$0] },
                                          tunnelRunning: tunnelRunning, journal: self.journal)
            }
        }
    }

    /// « Lancer à l'ouverture de session » est ACTIVÉ par défaut (§6.4) : on l'inscrit une seule fois,
    /// au premier lancement depuis /Applications ; ensuite seul le réglage décide.
    private func registerLoginItemOnce() {
        let key = "loginItemInitialized"
        guard !UserDefaults.standard.bool(forKey: key), Bundle.main.bundlePath.hasPrefix("/Applications/") else { return }
        UserDefaults.standard.set(true, forKey: key)
        UserDefaults.standard.set(true, forKey: Self.loginItemRenamedKey)
        do {
            try SMAppService.mainApp.register()
            journal.log("ouverture de session : Adeona inscrit (réglage par défaut, modifiable dans Réglages)")
        } catch {
            journal.log("ouverture de session : inscription impossible (\(error.localizedDescription))")
        }
    }

    private static let loginItemRenamedKey = "loginItemRenamedToAdeona"

    /// Renommage du 17/12/2026 (NetHealth → Adeona) : le dossier d'Application Support a suivi
    /// (AppFolders), et une ouverture de session déjà active est réinscrite une fois, pour qu'elle
    /// vise Adeona.app et non plus NetHealth.app. Un choix « désactivée » est respecté.
    private func logRenameFromNetHealth() {
        switch AppFolders.migrated {
        case .moved: journal.log("renommage : dossier NetHealth d'Application Support repris sous Adeona")
        case .failed(let reason): journal.log("renommage : dossier NetHealth NON repris (\(reason)) · profil et statistiques à déplacer à la main")
        case .none: break
        }
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: "loginItemInitialized"), !defaults.bool(forKey: Self.loginItemRenamedKey),
              Bundle.main.bundlePath.hasPrefix("/Applications/") else { return }
        defaults.set(true, forKey: Self.loginItemRenamedKey)
        guard SMAppService.mainApp.status == .enabled else {
            journal.log("renommage : ouverture de session non réinscrite (état \(SMAppService.mainApp.status.rawValue) : désactivée ou à approuver)")
            return
        }
        do {
            try SMAppService.mainApp.register()
            journal.log("renommage : ouverture de session réinscrite pour Adeona")
        } catch {
            journal.log("renommage : réinscription de l'ouverture de session impossible (\(error.localizedDescription))")
        }
    }

    /// L'interface est-elle au forfait (iPhone, routeur mobile, partage Wi-Fi de l'iPhone) ?
    func isMetered(_ index: UInt32?) -> Bool {
        guard let index else { return false }
        return interfaces.infos.first { $0.index == index }?.kind.isMetered ?? false
    }

    /// Ce que la surveillance fait en notifications (cadrage du 12/12, N1-N4).
    private func notify(_ event: MonitorEvent) {
        let enabled = prefs.notifications
        switch event {
        case .switched(let target, .committed):
            let info = interfaces.infos.first { $0.index == target }
            let expected = surveillance.expectedReturn(carrier: target)
            notifier.submit(NoticeText.fallback(carrierName: info?.displayName, metered: info?.kind.isMetered ?? false,
                                                preferredName: interfaceName(expected?.target), estimate: expected?.seconds,
                                                preferredMetered: isMetered(expected?.target)),
                            enabled: enabled)
        case .returned(let target, .committed):
            notifier.submit(NoticeText.returned(targetName: interfaceName(target), metered: isMetered(target)), enabled: enabled)
        case .degraded:
            // La seule connexion de secours est derrière un portail : le dire.
            if let blocked = surveillance.portalBlocked.first {
                notifier.submit(NoticeText.portalBlocked(networkName: interfaceName(blocked)), enabled: enabled)
            } else {
                notifier.submit(NoticeText.tunnelDown(), enabled: enabled)
            }
        case .waiting:
            // Aucune connexion nulle part : pas une panne du tunnel. Une alerte « Tunnel en panne »
            // retenue, ou montrée quand une connexion était encore là, est retirée.
            notifier.withdraw(.tunnel)
        case .portal(let index, false) where surveillance.health == .degraded:
            notifier.submit(NoticeText.portalBlocked(networkName: interfaceName(index)), enabled: enabled)
        case .recovered(_, let interface):
            let via = interface ?? tunnel.lastStatus?.boundIfIndex
            notifier.submit(NoticeText.tunnelBack(viaName: interfaceName(via)), enabled: enabled)
        default:
            break
        }
    }

    /// Sur une connexion de secours, dès que la connexion habituelle est revenue : la notification
    /// du repli donne le délai estimé du retour et le bouton « Revenir maintenant » (T3, T4).
    private func announceExpectedReturn() {
        // Repli défait autrement que par le retour automatique (à la main, mode changé, tunnel
        // arrêté) : la notification « connexion de secours » ne dit plus vrai.
        if surveillance.backup == nil { notifier.dismiss(.connection) }
        if surveillance.health == nil { notifier.dismiss(.tunnel) }
        guard let backup = surveillance.backup, notifier.isOpen(.connection),
              tunnel.lastStatus?.boundIfIndex == backup.carrier,
              let expected = surveillance.expectedReturn(carrier: backup.carrier, express: expressTask != nil) else { return }
        let info = interfaces.infos.first { $0.index == backup.carrier }
        notifier.submit(NoticeText.fallback(carrierName: info?.displayName, metered: info?.kind.isMetered ?? false,
                                            preferredName: interfaceName(expected.target), estimate: expected.seconds,
                                            preferredMetered: isMetered(expected.target), role: .update),
                        enabled: prefs.notifications)
    }

    /// « Revenir maintenant » (T4) : le clic sur la connexion habituelle, donc une bascule gardée
    /// manuelle (elle suspend le retour automatique comme un clic dans le menu).
    func returnNow() async {
        guard let carrier = tunnel.lastStatus?.boundIfIndex,
              let expected = surveillance.expectedReturn(carrier: carrier) else {
            journal.log("notification : « Revenir maintenant » sans connexion habituelle disponible")
            return
        }
        journal.log("notification : « Revenir maintenant » vers \(interfaceName(expected.target) ?? "l'interface \(expected.target)")")
        await switchTunnel(to: expected.target)
    }

    /// La liste des interfaces vient d'être relue : le score oublie celles qui ont disparu, et une
    /// connexion gratuite qui apparaît pendant que le tunnel est au forfait lance le retour express.
    private func interfacesSeen() {
        logWifiCost()
        let appeared = scorer.noteInterfaces(interfaces.infos)
        guard !appeared.isEmpty else { return }
        startExpress(appeared: appeared)
    }

    /// Retour express vers la mieux classée de `appeared` (apparue, ou portail tout juste passé),
    /// si le tunnel est au forfait.
    private func startExpress(appeared: [InterfaceInfo]) {
        guard expressTask == nil, surveillance.isRunning,
              let carrier = tunnel.lastStatus?.boundIfIndex, carrier != 0,
              let host = WgQuickFacts(config: tunnel.wgQuickConfig)?.endpoint.host,
              let candidate = ExpressReturn.candidate(appeared: appeared, carrier: interfaces.infos.first { $0.index == carrier },
                                                      order: prefs.fallbackOrder, mode: surveillance.mode),
              // Suspendu par un clic (T5), ou rien à attendre : pas de rafale.
              surveillance.expectedReturn(carrier: carrier) != nil else { return }
        expressTask = Task { [weak self] in
            await self?.expressReturn(to: candidate, from: carrier, host: host)
            self?.expressTask = nil
        }
    }

    /// Le coût du Wi-Fi connecté, au journal, une fois par réseau rejoint et à chaque changement
    /// (demande du 14/12 : le classement « iPhone · au forfait » ne se voyait que dans Connexions).
    /// Rien tant que macOS n'a pas répondu : avant, « non coûteux » n'est qu'une valeur par défaut.
    private func logWifiCost() {
        guard let wifi = interfaces.infos.first(where: { InterfaceKind.isWifi(displayName: $0.displayName) }),
              wifi.isUsable, WifiCost.shared.isKnown else {
            wifiCostLogged = nil
            return
        }
        let expensive = interfaces.wifiIsExpensive
        guard expensive != wifiCostLogged else { return }
        wifiCostLogged = expensive
        journal.log(expensive
            ? "Wi-Fi : macOS le dit coûteux (partage de connexion) · classé \(wifi.kind.label), au forfait"
            : "Wi-Fi : réseau ordinaire, non coûteux · classé \(wifi.kind.label)")
    }

    /// Retour express (cadrage du 12/12) : 3 tours de mesure à 5 s de la connexion apparue, la
    /// question du retour posée après chacun. Une perte rend la main au rythme normal (30 s).
    private func expressReturn(to candidate: InterfaceInfo, from carrier: UInt32, host: String) async {
        var target = candidate
        // §4 : un Wi-Fi n'est cru gratuit qu'une fois que macOS a dit s'il est coûteux. Avant, le
        // partage de connexion de l'iPhone passerait pour un Wi-Fi ordinaire.
        if InterfaceKind.isWifi(displayName: candidate.displayName) {
            guard await WifiCost.shared.waitUntilKnown(timeout: .seconds(5)) else {
                journal.log("retour express : macOS n'a pas dit si « \(candidate.displayName) » est coûteux, rythme normal")
                return
            }
            interfaces.refresh()
            guard let info = interfaces.infos.first(where: { $0.index == candidate.index }), info.isUsable,
                  !info.kind.isMetered else {
                journal.log("retour express : « \(candidate.displayName) » est un partage de connexion (coûteux), pas de retour")
                return
            }
            target = info
            // Portail à passer : mesurer maintenant ne mènerait à rien. Testé par
            // l'interface ; la surveillance le reteste toutes les 3 s et relance le retour express
            // dès qu'il est passé.
            if await surveillance.portalBlocks(target.index) {
                journal.log("retour express : « \(target.displayName) » a un portail à passer · retour dès qu'il est passé")
                return
            }
        }
        let carrierName = interfaceName(carrier) ?? "l'interface \(carrier)"
        journal.log("retour express : « \(target.displayName) » est apparue, tunnel au forfait sur « \(carrierName) » · "
                    + "\(ExpressReturn.rounds) mesures à \(Int(ExpressReturn.spacing)) s")
        var measured = 0
        var attempted = false
        // Une perte relance UNE fois la série (essai : portail tout juste passé, Wi-Fi qui
        // s'installe) avant de rendre la main au rythme normal.
        var series = ExpressSeries()
        let most = ExpressReturn.rounds * (ExpressSeries.restarts + 1)
        await scorer.expressRounds(for: target.index, host: host, count: most, spacing: ExpressReturn.spacing) { clean in
            measured += 1
            switch series.measured(clean: clean) {
            case .giveUp:
                self.journal.log("retour express : mesure \(measured) avec perte, série déjà relancée, retour au rythme normal")
                return false
            case .restart:
                self.journal.log("retour express : mesure \(measured) avec perte, série relancée une fois "
                                 + "(\(ExpressReturn.rounds) mesures à \(Int(ExpressReturn.spacing)) s)")
                return true
            case .ask:
                break
            }
            // La règle de retour décide (3 tours propres, anti-rebond, suspension) ; la bascule est gardée.
            self.expressAsking = true
            let outcome = await self.surveillance.considerReturnNow()
            self.expressAsking = false
            guard let outcome else { return series.clean < ExpressReturn.rounds }
            attempted = true
            self.journal.log("retour express vers « \(target.displayName) » : \(outcome.rawValue) après \(measured) mesures")
            if outcome == .committed {
                self.events.add(AppEvent(date: Date(), kind: .switching, severity: .good,
                                         text: "Retour express sur \(target.displayName) · forfait quitté",
                                         detail: AppEvent.Detail(.switched, to: target.displayName)))
            }
            return false
        }
        // Mesures propres mais retour retenu (anti-rebond après des coupures répétées, ou choix à la
        // main) : le dire, sinon la rafale s'arrête sans trace (essai du 14/12, 16:00).
        if !attempted, series.clean == ExpressReturn.rounds, let expected = surveillance.expectedReturn(carrier: carrier) {
            journal.log("retour express : \(measured) mesures sans perte, retour retenu par l'anti-rebond "
                        + "(coupures répétées) · \(NoticeText.delay(expected.seconds))")
        }
    }

    /// Toutes les 2 s : interfaces, statut de l'extension, et surveillance liée au tunnel.
    private func tick() async {
        if interfaces.mobileSubnets != prefs.mobileSubnets { interfaces.mobileSubnets = prefs.mobileSubnets }
        interfaces.refresh()
        interfacesSeen()
        surveillance.fallbackOrder = prefs.fallbackOrder
        let services = ServiceOrder.current()
        if services != networkServices { networkServices = services }
        if tunnel.isRunning {
            await tunnel.refreshStatus()
            checkExtensionBuild()
            await surveillance.beat(tunnel: tunnel, lister: interfaces, journal: journal)
        }
        syncSurveillance()
        announceExpectedReturn()
        notifier.tick(enabled: prefs.notifications)
        await reconcileVoyage()
        checkHomeExit()
        // Dernière porteuse connue : c'est sur elle que le tunnel remontera.
        if let carrier = state.carrier, carrier.name != prefs.lastCarrierName { prefs.lastCarrierName = carrier.name }
    }

    /// La surveillance démarre avec le tunnel et s'arrête avec lui (§3, ajout 4).
    private func syncSurveillance() {
        // « En service » = monté ou en reconnexion : une reconnexion passagère n'est ni une coupure
        // ni une montée.
        let running = tunnel.isRunning
        if !running {
            surveillanceArmed = true
            if surveillance.isRunning { surveillance.stop(journal: journal) }
        } else if surveillanceArmed, tunnel.status == .connected {
            surveillanceArmed = false
            if !surveillance.isRunning { surveillance.start(tunnel: tunnel, lister: interfaces, journal: journal) }
        }
        // Montée et coupure du tunnel : des événements, sauf l'état trouvé au lancement.
        if let before = tunnelWasUp, before != running {
            events.add(.tunnelChanged(up: running, via: state.carrier?.displayName, at: Date()))
        }
        tunnelWasUp = running
    }
}

/// Préférences d'interface, dans UserDefaults (§3, ajout 5).
@Observable
@MainActor
final class Preferences {
    enum IconStyle: String, CaseIterable {
        case bars, lanes, glyphs
        var label: String {
            switch self {
            case .bars: return String(localized: "Barres")
            case .lanes: return String(localized: "Voies")
            case .glyphs: return String(localized: "Glyphes")
            }
        }
    }

    enum IconText: String, CaseIterable {
        case none, rtt, interface
        var label: String {
            switch self {
            case .none: return String(localized: "Aucun")
            case .rtt: return String(localized: "RTT du tunnel")
            case .interface: return String(localized: "Interface en cours")
            }
        }
    }

    var iconStyle: IconStyle = IconStyle(rawValue: UserDefaults.standard.string(forKey: "iconStyle") ?? "") ?? .bars {
        didSet { UserDefaults.standard.set(iconStyle.rawValue, forKey: "iconStyle") }
    }

    var iconText: IconText = IconText(rawValue: UserDefaults.standard.string(forKey: "iconText") ?? "") ?? .none {
        didSet { UserDefaults.standard.set(iconText.rawValue, forKey: "iconText") }
    }

    /// « Couleur en cas d'alerte » : activée par défaut.
    var alertColor: Bool = (UserDefaults.standard.object(forKey: "iconAlertColor") as? Bool) ?? true {
        didSet { UserDefaults.standard.set(alertColor, forKey: "iconAlertColor") }
    }

    /// Mode de bascule au lancement : "last" (le dernier utilisé) ou la valeur d'un `MonitorMode`.
    var startupMode: String = UserDefaults.standard.string(forKey: "startupMode") ?? "last" {
        didSet { UserDefaults.standard.set(startupMode, forKey: "startupMode") }
    }

    /// Nom affiché du hub dans le menu ; vide = l'hôte de l'endpoint.
    var hubName: String = UserDefaults.standard.string(forKey: "hubName") ?? "" {
        didSet { UserDefaults.standard.set(hubName, forKey: "hubName") }
    }

    /// Nom affiché de la maison ; vide = « Maison ».
    var homeName: String = UserDefaults.standard.string(forKey: "homeName") ?? "" {
        didSet { UserDefaults.standard.set(homeName, forKey: "homeName") }
    }

    /// Nom BSD de la dernière interface qui a porté le tunnel.
    var lastCarrierName: String? = UserDefaults.standard.string(forKey: "lastCarrierName") {
        didSet { UserDefaults.standard.set(lastCarrierName, forKey: "lastCarrierName") }
    }

    /// Ordre de repli : celui de la surveillance, du menu et de l'icône. `completed` : un ordre
    /// enregistré avant le 06/12 reçoit la famille « routeur mobile » en dernier, sans être modifié.
    var fallbackOrder: FallbackOrder = FallbackOrder(rawValues: UserDefaults.standard.stringArray(forKey: "fallbackOrder")).completed {
        didSet { UserDefaults.standard.set(fallbackOrder.rawValues, forKey: "fallbackOrder") }
    }

    /// Réseaux des routeurs mobiles branchés en Ethernet, tels que saisis (cadrage du 06/12, T3 :
    /// `192.168.10.0/24` au départ). Vide = aucun, tout lien filaire est un Ethernet ordinaire.
    var mobileSubnetsText: String = UserDefaults.standard.string(forKey: "mobileSubnets") ?? MobileSubnets.standardText {
        didSet { UserDefaults.standard.set(mobileSubnetsText, forKey: "mobileSubnets") }
    }

    var mobileSubnets: MobileSubnets { MobileSubnets(text: mobileSubnetsText) }

    /// Notifications macOS (cadrage du 12/12, T2) : activées par défaut.
    var notifications: Bool = (UserDefaults.standard.object(forKey: "notifications") as? Bool) ?? true {
        didSet { UserDefaults.standard.set(notifications, forKey: "notifications") }
    }
}
