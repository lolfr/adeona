// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — spike zéro (§13.3) : extension minimale.
//
// L'extension n'a aucune logique de décision (CDC §6.3) : elle monte le tunnel
// WireGuard décrit par la configuration enregistrée, épingle ses sockets UDP sur
// l'interface que l'app lui désigne, et rapporte son état.
// Deux amendements à ce principe : la reconnaissance de la maison (`HomeWatcher`, §7.4) et, depuis le
// 08/12, le relais de la surveillance quand l'app se tait (`RelayWatcher`, cadrage du 06/12).
// Depuis le 10/12, le mode Voyage (« tout par le tunnel », cadrage du 10/12) : l'app décide quand,
// l'extension l'applique, et le suspend d'elle-même quand la maison est prouvée (T2).

import Foundation
import AdeonaCore
import NetworkExtension
import WireGuardKit
import os

final class PacketTunnelProvider: NEPacketTunnelProvider {

    private let log = Logger(subsystem: AdeonaIDs.tunnelLogSubsystem, category: "provider")
    private let wgLog = Logger(subsystem: AdeonaIDs.tunnelLogSubsystem, category: "wireguard-go")

    /// Configuration du tunnel monté, gardée pour reconstruire les réglages réseau (§7.4).
    private var tunnelConfiguration: TunnelConfiguration?
    /// Heure du dernier changement réussi des routes du tunnel (écrite depuis le rappel de
    /// setTunnelNetworkSettings, lue par `status` : d'où le verrou).
    private let lastRouteChange = OSAllocatedUnfairLock<Date?>(initialState: nil)
    /// Reconnaissance de la maison et mode à trois états (§7.4) ; l'état du split vit dans le surveillant.
    private lazy var homeWatcher = HomeWatcher { [weak self] on, cover, reason, done in
        guard let self else { return done(false) }
        self.applySplit(on, cover: cover, reason: reason) { error, _ in done(error == nil) }
    }

    /// Relais de la surveillance app fermée. Créé, lu et arrêté sur l'acteur principal seulement.
    private var relay: RelayWatcher?
    /// Une réaction du relais est en cours (relance, repli) : les ordres de l'app qui toucheraient
    /// aux mêmes sockets sont refusés le temps qu'elle finisse (cadrage §5, « double commande »).
    private let relayReacting = OSAllocatedUnfairLock<Bool>(initialState: false)

    /// Mode Voyage : appliqué ou non, maison prouvée ou non, et dernier état demandé du split (pour
    /// reconstruire les réglages réseau à l'identique quand le mode change).
    private struct VoyageState {
        var on = false
        /// Sortie du mode : revient au relais quand le mode s'éteint.
        var exit: VoyageExit = .relay
        var homeRecognized = false
        var splitEnabled = true
        var splitCover = false
        /// Les derniers réglages posés portaient des résolveurs (défaut, `VoyageSettings`).
        var dnsApplied = false
        /// Allumage retenu jusqu'à la première décision « maison ou pas » (`VoyageStartGate`).
        var gate = VoyageStartGate()
        /// Sortie demandée pendant l'attente.
        var pendingExit: VoyageExit = .relay
    }
    private let voyageState = OSAllocatedUnfairLock<VoyageState>(initialState: VoyageState())
    /// Profil de site remis par l'app (`AdeonaIDs.siteProfileKey`, puis commande `profile`).
    private let site = OSAllocatedUnfairLock<SiteProfile>(initialState: .empty)

    /// La maison à reconnaître : celle du profil, à condition que le réseau du hub soit connu. Sans
    /// lui, tous les AllowedIPs sont du split : les retirer chez soi couperait aussi le hub.
    private static func recognizable(_ profile: SiteProfile) -> SiteProfile.Home? {
        profile.hub == nil ? nil : profile.home
    }

    private lazy var adapter: WireGuardAdapter = {
        WireGuardAdapter(with: self) { [wgLog] level, message in
            switch level {
            case .verbose: wgLog.info("\(message, privacy: .public)")
            case .error: wgLog.error("\(message, privacy: .public)")
            }
        }
    }()

    // MARK: - Lifecycle

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        log.notice("startTunnel (backend \(WireGuardAdapter.backendVersion, privacy: .public))")

        guard let providerProtocol = protocolConfiguration as? NETunnelProviderProtocol,
              let wgQuickConfig = providerProtocol.providerConfiguration?[AdeonaIDs.wgQuickConfigKey] as? String else {
            log.error("No wg-quick configuration in providerConfiguration")
            completionHandler(TunnelProviderError.missingConfiguration)
            return
        }

        let configuration: TunnelConfiguration
        do {
            configuration = try TunnelConfiguration(fromWgQuickConfig: wgQuickConfig, called: "Adeona")
        } catch {
            log.error("Invalid wg-quick configuration: \(String(describing: error), privacy: .public)")
            completionHandler(TunnelProviderError.invalidConfiguration(String(describing: error)))
            return
        }

        // CDC §12.3 / D3 : jamais de sortie Internet par défaut. Un préfixe /0 est refusé.
        if let fullTunnel = configuration.peers.flatMap(\.allowedIPs).first(where: { $0.networkPrefixLength == 0 }) {
            log.error("Refusing full-tunnel AllowedIPs \(fullTunnel.stringRepresentation, privacy: .public)")
            completionHandler(TunnelProviderError.fullTunnelRefused(fullTunnel.stringRepresentation))
            return
        }

        // Profil de site : celui des options de montée (l'app, le plus frais), sinon celui de la
        // configuration (montée par le système). Absent ou illisible = profil vide.
        let encodedProfile = (options?[AdeonaIDs.siteProfileKey] as? String)
            ?? (providerProtocol.providerConfiguration?[AdeonaIDs.siteProfileKey] as? String)
        let profile = encodedProfile.flatMap(SiteProfile.init(encoded:)) ?? .empty
        site.withLock { $0 = profile }
        log.notice("Site profile: home=\(profile.home != nil) hub=\(profile.hub != nil) probes=\(profile.probes != nil)")
        if profile.home != nil, profile.hub == nil { log.notice("Site profile: [Home] without [Hub], home recognition off") }
        homeWatcher.setHome(Self.recognizable(profile))

        // Épinglage initial demandé par l'app : posé avant la montée, il vaut dès le premier handshake.
        if let initial = options?[AdeonaIDs.initialInterfaceIndexOption] as? NSNumber, initial.uint32Value != 0 {
            log.notice("Initial pin requested on interface index \(initial.uint32Value)")
            adapter.setBoundInterface(index: initial.uint32Value) { _ in }
        }

        adapter.start(tunnelConfiguration: Self.withoutDNS(configuration)) { [weak self] error in
            guard let self else { return }
            if let error {
                self.log.error("Adapter start failed: \(String(describing: error), privacy: .public)")
                completionHandler(TunnelProviderError.adapter(String(describing: error)))
                return
            }
            self.tunnelConfiguration = configuration
            self.log.notice("Tunnel up on \(self.adapter.interfaceName ?? "?", privacy: .public)")
            completionHandler(nil)
            // Après la montée : le tunnel démarre split annoncé ; le mode automatique le retirera
            // si la maison est prouvée (preuve TLS puis 5 s stables).
            self.homeWatcher.onRecognition = { [weak self] recognized in self?.homeChanged(recognized) }
            self.homeWatcher.onFirstDecision = { [weak self] home in self?.firstHomeDecision(home) }
            self.homeWatcher.start()
            self.startRelay(wgQuickConfig: wgQuickConfig)
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        log.notice("stopTunnel reason=\(reason.rawValue)")
        homeWatcher.stop()
        voyageState.withLock { $0 = VoyageState() }
        Task { @MainActor [weak self] in
            self?.relay?.stop()
            self?.relay = nil
            self?.relayReacting.withLock { $0 = false }
        }
        adapter.stop { [log] error in
            if let error {
                log.error("Adapter stop failed: \(String(describing: error), privacy: .public)")
            }
            completionHandler()
        }
    }

    // MARK: - App messages (CDC §6.3)

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)? = nil) {
        guard let completionHandler else { return }
        let command: TunnelCommand
        do {
            command = try JSONDecoder.tunnel.decode(TunnelCommand.self, from: messageData)
        } catch {
            log.error("Undecodable app message: \(String(describing: error), privacy: .public)")
            completionHandler(encode(TunnelReply(ok: false, cmd: .status, error: "undecodable message: \(error)")))
            return
        }
        guard command.v == 1 else {
            completionHandler(encode(TunnelReply(ok: false, cmd: command.cmd, error: "unsupported protocol version \(command.v)")))
            return
        }

        let started = DispatchTime.now()
        func elapsedMs() -> Double {
            Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000
        }

        // Double commande : pendant une réaction du relais, l'app n'épingle ni ne relance.
        let touchesSockets = command.cmd == .pin || command.cmd == .unpin || command.cmd == .rebind || command.cmd == .voyage
        if touchesSockets, relayReacting.withLock({ $0 }) {
            log.notice("\(command.cmd.rawValue, privacy: .public) refused: relay reaction in progress")
            completionHandler(encode(TunnelReply(ok: false, cmd: command.cmd, error: "relais : réaction de l'extension en cours")))
            return
        }

        switch command.cmd {
        case .heartbeat:
            Task { @MainActor [weak self] in
                guard let self, let relay = self.relay else {
                    completionHandler(self?.encode(TunnelReply(ok: false, cmd: .heartbeat, error: "relais non démarré")))
                    return
                }
                let report = relay.heartbeat(command.relay)
                completionHandler(self.encode(TunnelReply(ok: true, cmd: .heartbeat, relayInCharge: report.wasInCharge,
                                                          relayEvents: report.events, relayDropped: report.dropped)))
            }

        case .pin, .unpin:
            let index = command.cmd == .pin ? (command.ifIndex ?? 0) : 0
            if command.cmd == .pin && index == 0 {
                completionHandler(encode(TunnelReply(ok: false, cmd: .pin, error: "pin requires a non-zero ifIndex")))
                return
            }
            log.notice("PIN request ifIndex=\(index)")
            adapter.setBoundInterface(index: index) { [weak self] error in
                let ms = elapsedMs()
                if let error {
                    self?.log.error("PIN failed ifIndex=\(index) after \(ms, format: .fixed(precision: 2)) ms: \(String(describing: error), privacy: .public)")
                    completionHandler(self?.encode(TunnelReply(ok: false, cmd: command.cmd, error: String(describing: error), ifIndex: index, providerElapsedMs: ms)))
                } else {
                    self?.log.notice("PIN done ifIndex=\(index) in \(ms, format: .fixed(precision: 2)) ms")
                    completionHandler(self?.encode(TunnelReply(ok: true, cmd: command.cmd, ifIndex: index, providerElapsedMs: ms)))
                }
            }

        case .rebind:
            log.notice("REBIND request")
            adapter.rebind { [weak self] error in
                let ms = elapsedMs()
                if let error {
                    self?.log.error("REBIND failed after \(ms, format: .fixed(precision: 2)) ms: \(String(describing: error), privacy: .public)")
                    completionHandler(self?.encode(TunnelReply(ok: false, cmd: .rebind, error: String(describing: error), providerElapsedMs: ms)))
                } else {
                    self?.log.notice("REBIND done in \(ms, format: .fixed(precision: 2)) ms")
                    completionHandler(self?.encode(TunnelReply(ok: true, cmd: .rebind, providerElapsedMs: ms)))
                }
            }

        case .splitRoutes:
            // §7.4, spike « route à chaud » : seuls les réglages réseau changent. wireguard-go, ses
            // pairs, ses AllowedIPs et l'épinglage ne sont pas touchés (contrairement à
            // adapter.update, qui renvoie toute la config avec replace_peers). Sur macOS, un
            // changement de chemin ne réapplique pas les réglages (WireGuardAdapter ne fait que
            // wgBumpSockets) : une route retirée le reste pendant les bascules.
            guard let enabled = command.enabled else {
                completionHandler(encode(TunnelReply(ok: false, cmd: .splitRoutes, error: "splitRoutes requires `enabled`")))
                return
            }
            applySplit(enabled, reason: "banc : commande splitRoutes") { [weak self] error, routes in
                guard let self else { return }
                if error == nil { self.homeWatcher.noteManual(splitOn: enabled) }
                let state = self.homeWatcher.snapshot
                completionHandler(self.encode(TunnelReply(ok: error == nil, cmd: .splitRoutes, error: error, providerElapsedMs: elapsedMs(),
                                                          splitRoutes: error == nil ? enabled : state.splitOn, routes: routes,
                                                          mode: error == nil ? (enabled ? .alwaysHub : .neverHub) : state.mode)))
            }

        case .routeMode:
            guard let mode = command.mode else {
                completionHandler(encode(TunnelReply(ok: false, cmd: .routeMode, error: "routeMode requires `mode`")))
                return
            }
            homeWatcher.setMode(mode) { [weak self] ok, splitOn, reason in
                completionHandler(self?.encode(TunnelReply(ok: ok, cmd: .routeMode, error: ok ? nil : "routes non appliquées",
                                                           providerElapsedMs: elapsedMs(), splitRoutes: splitOn, mode: mode, reason: reason)))
            }

        case .voyage:
            guard let enabled = command.enabled else {
                completionHandler(encode(TunnelReply(ok: false, cmd: .voyage, error: "voyage requires `enabled`")))
                return
            }
            setVoyage(enabled, exit: command.exit ?? .relay, reason: "demandé par l'app") { [weak self] error in
                guard let self else { return }
                let state = self.voyageState.withLock { $0 }
                completionHandler(self.encode(TunnelReply(ok: error == nil, cmd: .voyage, error: error, providerElapsedMs: elapsedMs(),
                                                          voyage: state.on, homeRecognized: state.homeRecognized,
                                                          voyageExit: state.exit, voyagePending: state.gate.isWaiting,
                                                          voyageWaitMs: state.gate.waitedMs,
                                                          voyageWaitTimedOut: state.gate.verdict == .timedOut)))
            }

        case .profile:
            guard let encoded = command.profile, let profile = SiteProfile(encoded: encoded) else {
                completionHandler(encode(TunnelReply(ok: false, cmd: .profile, error: "profile requires a readable `profile`")))
                return
            }
            let previous = site.withLock { state -> SiteProfile in
                let old = state
                state = profile
                return old
            }
            log.notice("PROFILE received: home=\(profile.home != nil) hub=\(profile.hub != nil) changed=\(previous != profile)")
            homeWatcher.setHome(Self.recognizable(profile))
            // Réseau du hub, couverture et résolveur entrent dans les réglages réseau : on les refait.
            let state = voyageState.withLock { $0 }
            if tunnelConfiguration != nil, previous != profile {
                applySplit(state.splitEnabled, cover: state.splitCover, reason: "profil de site changé") { [weak self] error, _ in
                    completionHandler(self?.encode(TunnelReply(ok: error == nil, cmd: .profile, error: error, providerElapsedMs: elapsedMs())))
                }
            } else {
                completionHandler(encode(TunnelReply(ok: true, cmd: .profile, providerElapsedMs: elapsedMs())))
            }

        case .probe:
            guard let tunnelHost = command.tunnelHost, let publicHost = command.publicHost else {
                completionHandler(encode(TunnelReply(ok: false, cmd: .probe, error: "probe requires `tunnelHost` and `publicHost`")))
                return
            }
            let utun = adapter.interfaceName
            log.notice("PROBE request tunnel=\(tunnelHost, privacy: .public) public=\(publicHost, privacy: .public)")
            // Hors de la file du fournisseur : les échos bloquent jusqu'à leur délai.
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let report = ExtensionProbe.run(tunnelHost: tunnelHost, publicHost: publicHost, utunName: utun)
                self?.log.notice("PROBE done in \(elapsedMs(), format: .fixed(precision: 0)) ms")
                completionHandler(self?.encode(TunnelReply(ok: true, cmd: .probe, providerElapsedMs: elapsedMs(), probe: report)))
            }

        case .status:
            adapter.getBoundInterface { [weak self] boundIndex in
                guard let self else { return }
                self.adapter.getRuntimeConfiguration { [weak self] uapi in
                    guard let self else { return }
                    var status = UAPIStatusParser.parse(
                        uapi ?? "",
                        utunName: self.adapter.interfaceName,
                        boundIfIndex: boundIndex,
                        backendVersion: WireGuardAdapter.backendVersion
                    )
                    status.extensionBuild = Bundle.main.infoDictionary?["CFBundleVersion"] as? String
                    status.extensionVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
                    let watched = self.homeWatcher.snapshot
                    completionHandler(self.encode(TunnelReply(ok: uapi != nil, cmd: .status, error: uapi == nil ? "backend not running" : nil, ifIndex: boundIndex, providerElapsedMs: elapsedMs(), status: status,
                                                              splitRoutes: watched.splitOn, mode: watched.mode, reason: watched.reason,
                                                              routeChangeAgeMs: self.lastRouteChange.withLock { $0 }.map { Date().timeIntervalSince($0) * 1000 },
                                                              voyage: self.voyageState.withLock { $0.on },
                                                              homeRecognized: self.voyageState.withLock { $0.homeRecognized },
                                                              voyageExit: self.voyageState.withLock { $0.exit },
                                                              voyagePending: self.voyageState.withLock { $0.gate.isWaiting },
                                                              voyageWaitMs: self.voyageState.withLock { $0.gate.waitedMs },
                                                              voyageWaitTimedOut: self.voyageState.withLock { $0.gate.verdict == .timedOut })))
                }
            }
        }
    }

    /// Annonce ou retire les préfixes du split à chaud (§7.4) : seuls les réglages réseau changent.
    /// wireguard-go, ses pairs, ses AllowedIPs et l'épinglage ne sont pas touchés (contrairement à
    /// adapter.update, qui renvoie toute la config avec replace_peers). Sur macOS, un changement de
    /// chemin ne réapplique pas les réglages (WireGuardAdapter ne fait que wgBumpSockets) : une route
    /// retirée le reste pendant les bascules (mesuré le 30/11).
    /// `cover` : split retiré EN MODE AUTOMATIQUE (maison reconnue) — la route de couverture
    /// `[Home] Route` du profil remplace alors les préfixes du split (seconde de fuite, §7.5).
    private func applySplit(_ enabled: Bool, cover: Bool = false, reason: String, completion: @escaping (_ error: String?, _ routes: [String]) -> Void) {
        guard let configuration = tunnelConfiguration else {
            completion("tunnel not started", [])
            return
        }
        let (voyage, exit, hadDNS) = voyageState.withLock { state -> (Bool, VoyageExit, Bool) in
            state.splitEnabled = enabled
            state.splitCover = cover
            return (VoyageSettings.voyageBuild(on: state.on, homeRecognized: state.homeRecognized), state.exit, state.dnsApplied)
        }
        let profile = site.withLock { $0 }
        // Sortie Maison : le Mac prend son adresse de sortie Maison dans le tunnel ;
        // le hub reconnaît le trafic à cette adresse et l'envoie à la maison.
        let exitAddress = voyage && exit == .home ? profile.hub?.homeExitAddress : nil
        let built = TunnelNetworkSettings.build(for: configuration, includeSplit: enabled,
                                                coverRoutes: !enabled && cover ? (profile.home?.route).map { [$0] } ?? [] : [],
                                                voyage: voyage, hubNetwork: profile.hub?.network,
                                                voyageDNS: profile.hub?.voyageDNS(for: exitAddress == nil ? .relay : .home) ?? [],
                                                exitAddress: exitAddress)
        let started = DispatchTime.now()
        let hasDNS = built.settings.dnsSettings != nil
        log.notice("SPLIT request enabled=\(enabled) routes=\(built.routes.joined(separator: " "), privacy: .public) reason=\(reason, privacy: .public)")
        let apply = { [weak self] in
            guard let self else { return }
            self.setTunnelNetworkSettings(built.settings) { [weak self] error in
                let ms = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000
                if let error {
                    self?.log.error("SPLIT failed enabled=\(enabled) after \(ms, format: .fixed(precision: 2)) ms: \(String(describing: error), privacy: .public)")
                    completion(String(describing: error), built.routes)
                } else {
                    self?.voyageState.withLock { $0.dnsApplied = hasDNS }
                    self?.lastRouteChange.withLock { $0 = Date() }
                    self?.log.notice("SPLIT done enabled=\(enabled) in \(ms, format: .fixed(precision: 2)) ms")
                    completion(nil, built.routes)
                }
            }
        }
        // Défaut : des réglages sans DNS laissaient en place les résolveurs du mode Voyage
        // (le résolveur du hub resté le DNS système à la maison, sortie pourtant directe). On efface d'abord.
        guard VoyageSettings.clearsFirst(hadDNS: hadDNS, willHaveDNS: hasDNS) else { return apply() }
        log.notice("SPLIT clearing settings first: resolvers no longer wanted")
        setTunnelNetworkSettings(nil) { [weak self] error in
            if let error { self?.log.error("SPLIT clear failed: \(String(describing: error), privacy: .public)") }
            apply()
        }
    }

    // MARK: - Mode Voyage (cadrage du 10/12)

    /// Allume ou éteint le mode : AllowedIPs du pair élargies à tout (`adapter.update`, qui réécrit au
    /// passage les réglages réseau à sa façon), puis épinglage et réglages réseau de Adeona
    /// réappliqués. Une demande déjà satisfaite ne fait rien.
    /// `exit` : changer de sortie mode allumé ne refait QUE les réglages réseau
    /// (adresse du tunnel et résolveurs) ; wireguard-go n'en sait rien, ses AllowedIPs couvrent déjà
    /// tout. Éteint, le mode revient au relais : la sortie Maison est un choix de séance.
    private func setVoyage(_ enabled: Bool, exit requested: VoyageExit = .relay, reason: String, completion: @escaping (String?) -> Void) {
        guard let base = tunnelConfiguration else { return completion("tunnel arrêté") }
        let exit: VoyageExit = enabled ? requested : .relay
        // Le mode n'est plus demandé : une attente de la décision maison s'arrête là.
        if !enabled { voyageState.withLock { $0.gate.cancel() } }
        let state = voyageState.withLock { $0 }
        if enabled && exit == .home && !(site.withLock { $0.hub?.hasHomeExit ?? false }) {
            return completion("aucune adresse de sortie Maison ([Hub] HomeExitAddress du profil)")
        }
        if state.on == enabled {
            guard enabled, state.exit != exit else { return completion(nil) }
            let split = voyageState.withLock { state -> (Bool, Bool) in
                state.exit = exit
                return (state.splitEnabled, state.splitCover)
            }
            log.notice("VOYAGE exit \(exit.rawValue, privacy: .public) requested : \(reason, privacy: .public)")
            applySplit(split.0, cover: split.1, reason: "sortie du mode Voyage : \(exit.rawValue)") { [weak self] error, _ in
                self?.log.notice("VOYAGE exit \(exit.rawValue, privacy: .public) \(error == nil ? "applied" : "settings FAILED", privacy: .public)")
                completion(error)
            }
            return
        }
        if enabled && state.homeRecognized { return completion("réseau de la maison reconnu : le mode y est suspendu") }
        if enabled && (site.withLock { $0.hub?.dns.isEmpty ?? true }) {
            return completion("aucun résolveur du hub ([Hub] DNS du profil) : le mode ne s'allume pas")
        }
        // Montage du tunnel : pas d'allumage avant la première décision « maison ou pas ».
        // Réponse tout de suite (`voyagePending`), l'allumage viendra de `firstHomeDecision` ou du
        // délai maximum.
        if enabled {
            let answer = voyageState.withLock { state -> VoyageStartGate.Answer in
                let answer = state.gate.request(now: Date())
                if answer == .wait { state.pendingExit = exit }
                return answer
            }
            if answer == .wait {
                log.notice("VOYAGE waiting for the first home decision (exit \(exit.rawValue, privacy: .public))")
                DispatchQueue.global().asyncAfter(deadline: .now() + VoyageStartGate.maxWait + 0.05) { [weak self] in
                    self?.voyageGateTimeout()
                }
                return completion(nil)
            }
        }
        let configuration = Self.withoutDNS(enabled ? Self.voyageConfiguration(from: base) : base)
        log.notice("VOYAGE \(enabled ? "ON" : "OFF", privacy: .public) exit \(exit.rawValue, privacy: .public) requested : \(reason, privacy: .public)")
        adapter.getBoundInterface { [weak self] index in
            guard let self else { return }
            self.adapter.update(tunnelConfiguration: configuration) { [weak self] error in
                guard let self else { return }
                if let error {
                    self.log.error("VOYAGE update failed: \(String(describing: error), privacy: .public)")
                    return completion(String(describing: error))
                }
                let finish = {
                    let split = self.voyageState.withLock { state -> (Bool, Bool) in
                        state.on = enabled
                        state.exit = exit
                        return (state.splitEnabled, state.splitCover)
                    }
                    self.applySplit(split.0, cover: split.1, reason: "mode Voyage \(enabled ? "allumé" : "éteint")") { error, _ in
                        self.log.notice("VOYAGE \(enabled ? "ON" : "OFF", privacy: .public) \(error == nil ? "applied" : "settings FAILED", privacy: .public)")
                        completion(error)
                    }
                }
                // L'épinglage survit en principe à update (le bind n'est pas recréé) ; on le repose
                // par prudence, sans quoi le tunnel suivrait la route par défaut.
                guard index != 0 else { return finish() }
                self.adapter.setBoundInterface(index: index) { _ in finish() }
            }
        }
    }

    /// Première décision « maison ou pas » de la montée : un allumage en attente se fait, ou non.
    private func firstHomeDecision(_ home: Bool) {
        let (action, exit) = voyageState.withLock { state in (state.gate.decided(home: home, now: Date()), state.pendingExit) }
        voyageGateActed(action, exit: exit)
    }

    private func voyageGateTimeout() {
        let (action, exit) = voyageState.withLock { state in (state.gate.tick(now: Date()), state.pendingExit) }
        voyageGateActed(action, exit: exit)
    }

    private func voyageGateActed(_ action: VoyageStartGate.Action, exit: VoyageExit) {
        switch action {
        case .none:
            return
        case .suspended(let ms):
            log.notice("VOYAGE stays suspended from start: home recognized after \(ms, format: .fixed(precision: 0)) ms")
        case .turnOn(let ms, let timedOut):
            let why = timedOut ? "décision maison non rendue en \(Int(VoyageStartGate.maxWait)) s : allumé quand même"
                : String(format: "décision maison : ailleurs, en %.0f ms", ms)
            setVoyage(true, exit: exit, reason: why) { _ in }
        }
    }

    /// Maison prouvée : le mode Voyage s'y suspend (T2). L'app le rallumera ailleurs, après le portail.
    private func homeChanged(_ recognized: Bool) {
        let suspend = voyageState.withLock { state -> Bool in
            state.homeRecognized = recognized
            return state.on && recognized
        }
        guard suspend else { return }
        setVoyage(false, reason: "réseau de la maison reconnu") { _ in }
    }

    /// La configuration telle que WireGuardKit la reçoit : SANS DNS. WireGuardKit pose ses propres
    /// réglages réseau au démarrage et à chaque `update` (allumage ou extinction du mode Voyage), DNS
    /// de la configuration compris ; nos réglages, posés juste après, ne les effaçaient pas. Le 11/12
    /// à 09:03, mode Voyage suspendu à la maison : `DNS = 1.1.1.1` réimposé par le tunnel, et plus aucune
    /// page ne se chargeait sur le Mac, app quittée comprise. Le DNS est décidé par
    /// `TunnelNetworkSettings.build` seul, qui garde la configuration complète.
    static func withoutDNS(_ configuration: TunnelConfiguration) -> TunnelConfiguration {
        var interface = configuration.interface
        interface.dns = []
        interface.dnsSearch = []
        return TunnelConfiguration(name: configuration.name, interface: interface, peers: configuration.peers)
    }

    /// La configuration du tunnel, AllowedIPs de chaque pair élargies à tout (`Voyage.allowedIPs`).
    static func voyageConfiguration(from base: TunnelConfiguration) -> TunnelConfiguration {
        let extra = Voyage.allowedIPs.compactMap { IPAddressRange(from: $0) }
        let peers = base.peers.map { peer -> PeerConfiguration in
            var copy = peer
            copy.allowedIPs += extra.filter { !copy.allowedIPs.contains($0) }
            return copy
        }
        return TunnelConfiguration(name: base.name, interface: base.interface, peers: peers)
    }

    // MARK: - Relais app fermée

    private func startRelay(wgQuickConfig: String) {
        guard let facts = WgQuickFacts(config: wgQuickConfig) else {
            log.error("RELAY not started: no endpoint or tunnel host in the configuration")
            return
        }
        let backend = RelayWatcher.Backend(
            rebind: { [weak self] in
                guard let self else { return "tunnel arrêté" }
                return await withCheckedContinuation { continuation in
                    self.adapter.rebind { error in continuation.resume(returning: error.map { String(describing: $0) }) }
                }
            },
            pin: { [weak self] index in
                guard let self else { return "tunnel arrêté" }
                return await withCheckedContinuation { continuation in
                    self.adapter.setBoundInterface(index: index) { error in
                        continuation.resume(returning: error.map { String(describing: $0) })
                    }
                }
            },
            boundInterface: { [weak self] in
                guard let self else { return 0 }
                return await withCheckedContinuation { continuation in
                    self.adapter.getBoundInterface { continuation.resume(returning: $0) }
                }
            },
            utunName: { [weak self] in self?.adapter.interfaceName },
            routeChangeAgeMs: { [weak self] in
                self?.lastRouteChange.withLock { $0 }.map { Date().timeIntervalSince($0) * 1000 }
            },
            setReacting: { [weak self] reacting in self?.relayReacting.withLock { $0 = reacting } }
        )
        Task { @MainActor [weak self] in
            guard let self else { return }
            let relay = RelayWatcher(facts: facts, backend: backend)
            self.relay = relay
            relay.start()
        }
    }

    private func encode(_ reply: TunnelReply) -> Data? {
        try? JSONEncoder.tunnel.encode(reply)
    }
}

/// Réglages réseau du tunnel, reconstruits comme `PacketTunnelSettingsGenerator.generateNetworkSettings()`
/// de WireGuardKit (vendor, interne au module), avec en plus la possibilité de retirer les préfixes
/// du split (§7.4). Toute divergence avec le générateur amont serait un changement de comportement
/// au moment du retrait : garder les deux alignés (MTU, adresses, routes de l'interface, DNS).
enum TunnelNetworkSettings {
    struct Built {
        var settings: NEPacketTunnelNetworkSettings
        /// Routes annoncées, pour le journal (« 10.8.0.1/32 », « 192.168.0.10/32 »…).
        var routes: [String]
    }

    /// `voyage` : en plus, tout Internet par le tunnel (complément des plages locales, `Voyage`), et
    /// les résolveurs du mode joints par le tunnel.
    /// `hubNetwork` : `[Hub] Network` du profil (`nil` : tout AllowedIPs est du split) ; `voyageDNS` :
    /// `[Hub] DNS`, les résolveurs du mode Voyage (ou ceux de la sortie Maison).
    /// `exitAddress` : sortie Maison du mode Voyage — l'adresse IPv4 du tunnel est
    /// remplacée par celle-ci, avec le même préfixe : le hub reconnaît la sortie à l'adresse source.
    static func build(for configuration: TunnelConfiguration, includeSplit: Bool, coverRoutes: [String] = [], voyage: Bool = false,
                      hubNetwork: String?, voyageDNS: [String], exitAddress: String? = nil) -> Built {
        var interface = configuration.interface
        if let exitAddress {
            interface.addresses = interface.addresses.map { range in
                guard range.address is IPv4Address,
                      let replaced = IPAddressRange(from: "\(exitAddress)/\(range.networkPrefixLength)") else { return range }
                return replaced
            }
        }
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")


        let mtu = interface.mtu ?? 0
        if mtu == 0 {
            settings.tunnelOverheadBytes = 80
        } else {
            settings.mtu = NSNumber(value: mtu)
        }

        var v4Addresses = [IPAddressRange](), v6Addresses = [IPAddressRange]()
        for range in interface.addresses {
            if range.address is IPv4Address { v4Addresses.append(range) } else { v6Addresses.append(range) }
        }

        var v4Routes = [NEIPv4Route](), v6Routes = [NEIPv6Route](), labels = [String]()
        /// Plages annoncées par le tunnel (AllowedIPs retenues et couverture) : un résolveur n'est
        /// imposé que s'il y tombe.
        var announced = [IPAddressRange]()
        // Routes de l'interface elle-même, avec passerelle (comme WireGuardKit).
        for range in interface.addresses {
            if range.address is IPv4Address {
                let route = NEIPv4Route(destinationAddress: "\(range.maskedAddress())", subnetMask: "\(range.subnetMask())")
                route.gatewayAddress = "\(range.address)"
                v4Routes.append(route)
            } else if range.address is IPv6Address {
                let route = NEIPv6Route(destinationAddress: "\(range.maskedAddress())", networkPrefixLength: NSNumber(value: range.networkPrefixLength))
                route.gatewayAddress = "\(range.address)"
                v6Routes.append(route)
            }
        }
        // AllowedIPs des pairs : ceux du hub toujours, ceux du split seulement si demandé.
        let hub = hubNetwork.flatMap { IPAddressRange(from: $0) }
        for range in configuration.peers.flatMap(\.allowedIPs) {
            let isHub = hub.map { contains($0, range) } ?? false
            guard includeSplit || isHub else { continue }
            labels.append(range.stringRepresentation)
            announced.append(range)
            if range.address is IPv4Address {
                v4Routes.append(NEIPv4Route(destinationAddress: "\(range.address)", subnetMask: "\(range.subnetMask())"))
            } else if range.address is IPv6Address {
                v6Routes.append(NEIPv6Route(destinationAddress: "\(range.address)", networkPrefixLength: NSNumber(value: range.networkPrefixLength)))
            }
        }

        // Routes de couverture (§7.4) : par le tunnel, moins précises que le LAN qu'elles couvrent.
        for range in coverRoutes.compactMap({ IPAddressRange(from: $0) }) where range.address is IPv4Address {
            labels.append("\(range.stringRepresentation) (couverture)")
            announced.append(range)
            v4Routes.append(NEIPv4Route(destinationAddress: "\(range.maskedAddress())", subnetMask: "\(range.subnetMask())"))
        }

        // Mode Voyage : Internet par le tunnel, réseau local et tailnet en direct (T8).
        if voyage {
            for range in Voyage.routesIPv4.compactMap({ IPAddressRange(from: $0) }) {
                v4Routes.append(NEIPv4Route(destinationAddress: "\(range.address)", subnetMask: "\(range.subnetMask())"))
            }
            // Adresse IPv4 des points d'accès : leur forme NAT64 reste hors du tunnel (Voyage.routesIPv6).
            let hubIPv4 = configuration.peers.compactMap { peer -> String? in
                guard let host = peer.endpoint?.host, case .ipv4(let address) = host else { return nil }
                return "\(address)"
            }
            let routes6 = Voyage.routesIPv6(hubIPv4: hubIPv4)
            for range in routes6.compactMap({ IPAddressRange(from: $0) }) {
                v6Routes.append(NEIPv6Route(destinationAddress: "\(range.address)", networkPrefixLength: NSNumber(value: range.networkPrefixLength)))
            }
            labels.append("Internet (voyage : \(Voyage.routesIPv4.count) routes IPv4, \(routes6.count) IPv6"
                          + (exitAddress.map { ", sortie Maison \($0)" } ?? ", sortie relais") + ")")
        }

        // DNS. Mode Voyage : les résolveurs du mode, joints par le tunnel. Sinon, seulement les
        // résolveurs de la configuration que le tunnel sait JOINDRE. Le 11/12, `DNS = 1.1.1.1` de la
        // configuration était imposé au système alors qu'aucune route du split n'y menait :
        // mDNSResponder envoyait ses requêtes dans utun, wireguard-go les jetait (aucun pair pour
        // 1.1.1.1), et sur l'iPhone, sans repli sur le Wi-Fi, plus aucun nom ne se résolvait.
        if voyage {
            let dns = NEDNSSettings(servers: voyageDNS)
            dns.matchDomains = [""]
            settings.dnsSettings = dns
        } else {
            let reachable = interface.dns.filter { server in
                let bits = server.address is IPv4Address ? 32 : 128
                guard let host = IPAddressRange(from: "\(server.address)/\(bits)") else { return false }
                return announced.contains { contains($0, host) }
            }
            if !reachable.isEmpty {
                let dns = NEDNSSettings(servers: reachable.map { $0.stringRepresentation })
                dns.searchDomains = interface.dnsSearch
                dns.matchDomains = [""]
                settings.dnsSettings = dns
                labels.append("DNS \(reachable.map(\.stringRepresentation).joined(separator: " "))")
            } else if !interface.dns.isEmpty {
                labels.append("DNS de la configuration ignorés (hors des routes du tunnel)")
            }
        }

        let v4 = NEIPv4Settings(addresses: v4Addresses.map { "\($0.address)" }, subnetMasks: v4Addresses.map { "\($0.subnetMask())" })
        v4.includedRoutes = v4Routes
        settings.ipv4Settings = v4
        var v6List = v6Addresses.map { "\($0.address)" }
        var v6Lengths = v6Addresses.map { NSNumber(value: min(120, $0.networkPrefixLength)) }
        // Mode Voyage sans adresse IPv6 dans la configuration : sans adresse, macOS ignore les routes
        // IPv6 du tunnel et l'IPv6 sort en direct (11/12). Voir `Voyage.ipv6Placeholder`.
        if voyage && v6List.isEmpty {
            v6List = [Voyage.ipv6Placeholder]
            v6Lengths = [NSNumber(value: 120)]
        }
        let v6 = NEIPv6Settings(addresses: v6List, networkPrefixLengths: v6Lengths)
        v6.includedRoutes = v6Routes
        settings.ipv6Settings = v6
        return Built(settings: settings, routes: labels)
    }

    /// `inner` est-il entièrement contenu dans `outer` (même famille, préfixe au moins aussi long,
    /// et même réseau une fois masqué au préfixe de `outer`) ?
    static func contains(_ outer: IPAddressRange, _ inner: IPAddressRange) -> Bool {
        guard (outer.address is IPv4Address) == (inner.address is IPv4Address),
              inner.networkPrefixLength >= outer.networkPrefixLength,
              let narrowed = IPAddressRange(from: "\(inner.address)/\(outer.networkPrefixLength)") else { return false }
        return narrowed.maskedAddress().rawValue == outer.maskedAddress().rawValue
    }
}

enum TunnelProviderError: LocalizedError {
    case missingConfiguration
    case invalidConfiguration(String)
    case fullTunnelRefused(String)
    case adapter(String)

    var errorDescription: String? {
        switch self {
        case .missingConfiguration: return "Aucune configuration wg-quick enregistrée."
        case .invalidConfiguration(let detail): return "Configuration wg-quick invalide : \(detail)"
        case .fullTunnelRefused(let prefix): return "AllowedIPs \(prefix) refusé : pas de full tunnel (CDC D3, §12.3)."
        case .adapter(let detail): return "WireGuardAdapter : \(detail)"
        }
    }
}
