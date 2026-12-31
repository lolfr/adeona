// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — spike zéro. Pilotage de l'extension via NETunnelProviderManager (§6.1, §6.3).

import Foundation
import AdeonaCore
@preconcurrency import NetworkExtension

@Observable
@MainActor
final class TunnelController {
    private(set) var manager: NETunnelProviderManager?
    private(set) var status: NEVPNStatus = .invalid
    private(set) var lastStatus: TunnelStatus?
    private(set) var lastError: String?

    // Bascule gardée en cours, pour l'interface (consigne du 30/11, §3) : étape, cible, dernier résultat.
    private(set) var switchPhase: SwitchPhase?
    private(set) var switchTarget: UInt32?
    private(set) var lastSwitch: SwitchReport?
    private(set) var lastSwitchAt: Date?

    func beginSwitch(target: UInt32) {
        switchTarget = target
        switchPhase = .preflight
    }

    func setSwitchPhase(_ phase: SwitchPhase) {
        switchPhase = phase
    }

    func endSwitch(_ report: SwitchReport) {
        switchPhase = nil
        switchTarget = nil
        lastSwitch = report
        lastSwitchAt = Date()
        onSwitch?(report)
    }

    /// Appelés pour le journal des événements typés (étape 4) : fin d'une bascule gardée, et
    /// changement d'état des routes du split.
    @ObservationIgnored var onSwitch: ((SwitchReport) -> Void)?
    @ObservationIgnored var onRoute: ((_ splitOn: Bool, _ reason: String?) -> Void)?
    /// wg-quick config telle qu'enregistrée dans les préférences VPN du système.
    var wgQuickConfig: String = ""
    /// Profil de site remis à l'extension (`SiteProfileStore`) : enregistré avec la configuration,
    /// et envoyé à chaud au tunnel qui tourne.
    @ObservationIgnored private(set) var siteProfile: SiteProfile = .empty

    var journal: Journal?
    private var statusTask: Task<Void, Never>?

    var isRunning: Bool { status == .connected || status == .reasserting }

    // MARK: - Préférences

    func load() async {
        do {
            let managers = try await NETunnelProviderManager.loadAllFromPreferences()
            let mine = managers.first { ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == AdeonaIDs.tunnel }
            if let mine {
                manager = mine
                wgQuickConfig = (mine.protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration?[AdeonaIDs.wgQuickConfigKey] as? String ?? ""
                journal?.log("tunnel: configuration chargée (\(mine.localizedDescription ?? "sans nom"))")
                await renameIfNeeded(mine)
            } else {
                journal?.log("tunnel: aucune configuration enregistrée")
            }
            observeStatus()
        } catch {
            fail("chargement des préférences : \(error.localizedDescription)", shown: String(localized: "chargement des préférences : \(error.localizedDescription)"))
        }
    }

    /// Renommage du 17/12/2026 : la configuration VPN enregistrée sous « NetHealth » prend le nom
    /// d'Adeona (Réglages Système › VPN), une fois. Le tunnel n'est pas touché.
    private func renameIfNeeded(_ manager: NETunnelProviderManager) async {
        guard manager.localizedDescription != Self.configurationName else { return }
        let previous = manager.localizedDescription ?? "sans nom"
        manager.localizedDescription = Self.configurationName
        do {
            try await manager.saveToPreferences()
            try await manager.loadFromPreferences()
            journal?.log("renommage : configuration VPN « \(previous) » renommée « \(Self.configurationName) »")
        } catch {
            journal?.log("renommage : configuration VPN non renommée (\(error.localizedDescription))")
        }
    }

    private static let configurationName = "Adeona"

    /// Enregistre la configuration wg-quick dans les préférences VPN (comme l'app WireGuard officielle).
    func save() async {
        let manager = self.manager ?? NETunnelProviderManager()
        let proto = NETunnelProviderProtocol()
        proto.providerBundleIdentifier = AdeonaIDs.tunnel
        proto.providerConfiguration = [AdeonaIDs.wgQuickConfigKey: wgQuickConfig,
                                       AdeonaIDs.siteProfileKey: siteProfile.encoded]
        proto.serverAddress = Self.endpointHost(in: wgQuickConfig) ?? "VPS"
        manager.protocolConfiguration = proto
        manager.localizedDescription = Self.configurationName
        manager.isEnabled = true
        do {
            try await manager.saveToPreferences()
            try await manager.loadFromPreferences()
            self.manager = manager
            observeStatus()
            lastError = nil
            journal?.log("tunnel: configuration enregistrée (endpoint \(proto.serverAddress ?? "?"))")
        } catch {
            fail("enregistrement : \(error.localizedDescription)", shown: String(localized: "enregistrement : \(error.localizedDescription)"))
        }
    }

    /// Le profil de site a changé. Tunnel actif : il le reçoit à chaud (commande `profile`), sans
    /// réenregistrer la configuration, ce qui pourrait le couper. Tunnel arrêté : on réenregistre,
    /// pour une montée par le système (à l'ouverture de session) ; une montée demandée par l'app le
    /// porte de toute façon dans ses options.
    func applySiteProfile(_ profile: SiteProfile) async {
        siteProfile = profile
        guard let manager else { return }
        guard status == .connected || status == .reasserting else {
            let stored = (manager.protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration?[AdeonaIDs.siteProfileKey] as? String
            if stored != profile.encoded, status == .disconnected || status == .invalid { await save() }
            return
        }
        do {
            let result = try await send(.profile(profile))
            journal?.log("profil : remis au tunnel" + (result.reply.ok ? "" : " · refusé (\(result.reply.error ?? "?"))"))
        } catch {
            journal?.log("profil : non remis au tunnel (\(error.localizedDescription)) · il le lira à la prochaine montée")
        }
    }

    // MARK: - Démarrage / arrêt

    func start(initialInterfaceIndex: UInt32?) {
        guard let manager else { fail("aucune configuration", shown: String(localized: "aucune configuration")); return }
        var options: [String: NSObject] = [AdeonaIDs.siteProfileKey: siteProfile.encoded as NSString]
        if let initialInterfaceIndex, initialInterfaceIndex != 0 {
            options[AdeonaIDs.initialInterfaceIndexOption] = NSNumber(value: initialInterfaceIndex)
        }
        do {
            try manager.connection.startVPNTunnel(options: options)
            lastError = nil
            journal?.log("tunnel: démarrage demandé" + (initialInterfaceIndex.map { " (épinglage initial ifIndex \($0))" } ?? ""))
        } catch {
            fail("démarrage : \(error.localizedDescription)", shown: String(localized: "démarrage : \(error.localizedDescription)"))
        }
    }

    func stop() {
        manager?.connection.stopVPNTunnel()
        journal?.log("tunnel: arrêt demandé")
    }

    // MARK: - Messages

    struct Roundtrip {
        var reply: TunnelReply
        /// Aller-retour app → extension → app, mesuré côté app.
        var roundtripMs: Double
    }

    enum MessageError: LocalizedError {
        case notRunning
        case noReply
        case transport(String)

        var errorDescription: String? {
            switch self {
            case .notRunning: return "le tunnel n'est pas démarré"
            case .noReply: return "pas de réponse de l'extension"
            case .transport(let detail): return detail
            }
        }
    }

    func send(_ command: TunnelCommand) async throws -> Roundtrip {
        guard let session = manager?.connection as? NETunnelProviderSession, isRunning || status == .connecting else {
            throw MessageError.notRunning
        }
        let data = try JSONEncoder.tunnel.encode(command)
        let started = DispatchTime.now()
        let replyData: Data? = try await withCheckedThrowingContinuation { continuation in
            do {
                try session.sendProviderMessage(data) { continuation.resume(returning: $0) }
            } catch {
                continuation.resume(throwing: MessageError.transport(error.localizedDescription))
            }
        }
        let ms = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000
        guard let replyData else { throw MessageError.noReply }
        let reply = try JSONDecoder.tunnel.decode(TunnelReply.self, from: replyData)
        return Roundtrip(reply: reply, roundtripMs: ms)
    }

    @discardableResult
    func pin(_ interface: NetInterface?) async -> Roundtrip? {
        let command: TunnelCommand = interface.map { .pin($0.index) } ?? .unpin
        do {
            let result = try await send(command)
            let target = interface.map { "\($0.name) (ifIndex \($0.index))" } ?? "aucune (désépinglé)"
            if result.reply.ok {
                journal?.log(String(format: "pin: %@ · extension %.1f ms · aller-retour %.1f ms", target, result.reply.providerElapsedMs ?? 0, result.roundtripMs))
            } else {
                journal?.log("pin: ÉCHEC \(target) : \(result.reply.error ?? "?")")
            }
            lastError = result.reply.ok ? nil : result.reply.error
            return result
        } catch {
            fail("pin : \(error.localizedDescription)", shown: String(localized: "pin : \(error.localizedDescription)"))
            return nil
        }
    }

    /// Essai de faisabilité de la surveillance app fermée (cadrage du 06/12, X1) : demande à
    /// l'extension ce qu'elle voit et peut sonder de l'intérieur, et l'écrit au journal. Lecture
    /// seule : rien ne change dans le tunnel.
    func probeExtension() async {
        guard let facts = WgQuickFacts(config: wgQuickConfig) else {
            journal?.log("essai extension : configuration illisible")
            return
        }
        do {
            let result = try await send(.probe(tunnelHost: facts.tunnelHost, publicHost: facts.endpoint.host))
            guard let report = result.reply.probe else {
                journal?.log("essai extension : ÉCHEC · \(result.reply.error ?? "réponse sans rapport")")
                return
            }
            func outcome(_ ms: Double?, _ failure: String?) -> String {
                ms.map { String(format: "répond en %.0f ms", $0) } ?? "ÉCHEC · \(failure ?? "?")"
            }
            journal?.log(String(format: "essai extension : rapport en %.0f ms · %d interface(s) · %d nom(s) par SystemConfiguration · principale : %@",
                                result.reply.providerElapsedMs ?? 0, report.interfaces.count, report.namedBySystemConfiguration,
                                report.primaryInterface ?? "illisible"))
            journal?.log("essai extension : écho par le tunnel (\(facts.tunnelHost), non lié) · \(outcome(report.tunnelEchoMs, report.tunnelEchoFailure))")
            journal?.log("essai extension : écho par le tunnel (\(facts.tunnelHost), lié à utun) · \(outcome(report.utunEchoMs, report.utunEchoFailure))")
            for interface in report.interfaces where !interface.ipv4.isEmpty {
                journal?.log("essai extension : \(interface.name) « \(interface.displayName ?? "sans nom") » \(interface.ipv4.joined(separator: ", ")) · écho lié vers \(facts.endpoint.host) · \(outcome(interface.echoMs, interface.echoFailure))")
            }
        } catch {
            journal?.log("essai extension : ÉCHEC · \(error.localizedDescription)")
        }
    }

    /// Préfixes du split annoncés par l'extension (dernier état connu ; nil = inconnu).
    private(set) var splitRoutes: Bool?
    /// Raison de l'état courant, telle que l'extension la donne (« maison reconnue par en0 · certificat OK »).
    private(set) var splitReason: String?
    /// Mode §7.4, mémorisé d'un lancement à l'autre et renvoyé à l'extension à chaque montée.
    private(set) var routeMode: RouteMode = RouteMode(rawValue: UserDefaults.standard.string(forKey: "routeMode") ?? "") ?? .automatic

    /// Change le mode (§7.4) et le mémorise.
    func setRouteMode(_ mode: RouteMode) async {
        routeMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: "routeMode")
        do {
            let result = try await send(.routeMode(mode))
            journal?.log("routes: mode \(mode.label) · \(result.reply.reason ?? "?")")
            if !result.reply.ok { lastError = result.reply.error }
            noteSplit(result.reply.splitRoutes, reason: result.reply.reason, routes: result.reply.routes ?? [])
        } catch {
            fail("mode des routes : \(error.localizedDescription)", shown: String(localized: "mode des routes : \(error.localizedDescription)"))
        }
    }

    // MARK: - Mode Voyage (cadrage du 10/12)

    /// Le mode est demandé (interrupteur du menu), mémorisé d'un lancement à l'autre. L'app le
    /// réapplique tant qu'il est demandé ; l'extension le suspend seule sur le réseau de la maison.
    private(set) var voyageWanted: Bool = UserDefaults.standard.bool(forKey: "voyageWanted")
    /// Appliqué dans l'extension (dernier état connu ; nil = inconnu ou extension trop ancienne).
    private(set) var voyageOn: Bool?
    /// L'extension a prouvé le réseau de la maison (le mode y est suspendu, T2).
    private(set) var homeRecognized: Bool?
    /// Sortie voulue du mode. Gardée d'un lancement à l'autre tant que le mode
    /// est demandé (un redémarrage en pleine séance la garde) ; remise au relais quand il s'éteint.
    private(set) var voyageExit: VoyageExit = VoyageExit(rawValue: UserDefaults.standard.string(forKey: "voyageExit") ?? "") ?? .relay
    /// Sortie en service dans l'extension (dernier état connu ; nil = inconnu, mode éteint).
    private(set) var voyageExitApplied: VoyageExit?
    /// L'extension retient l'allumage jusqu'à sa première décision « maison ou pas » (version 30).
    private(set) var voyagePending = false

    /// Maison reconnue ou quittée, telle que l'extension la rapporte : le journal dit quand le mode
    /// demandé est suspendu et quand il reprend (défaut : la suspension n'y apparaissait pas).
    private func noteHomeRecognized(_ recognized: Bool?, wasPending: Bool = false, waitMs: Double? = nil) {
        let before = homeRecognized
        homeRecognized = recognized
        guard voyageWanted, let recognized, before != recognized else { return }
        if recognized, wasPending {
            journal?.log("voyage : SUSPENDU dès le montage · réseau de la maison reconnu"
                         + (waitMs.map { String(format: " en %.0f ms", $0) } ?? ""))
        } else if recognized {
            journal?.log("voyage : SUSPENDU · réseau de la maison reconnu")
        } else if before == true {
            journal?.log("voyage : repris · réseau de la maison quitté, rallumage après le portail")
        }
    }

    /// Réponse de l'extension sur l'attente de la décision maison : journal de l'entrée en attente et
    /// de sa fin (allumage par l'extension, ou suspension dès le montage).
    private func noteVoyagePending(_ reply: TunnelReply) {
        let wasPending = voyagePending
        voyagePending = reply.voyagePending ?? false
        if voyagePending, !wasPending {
            journal?.log("voyage : en attente de la décision maison")
        } else if wasPending, !voyagePending, reply.voyage == true {
            let exit = (reply.voyageExit ?? .relay) == .home ? "Maison" : "Relais"
            let how = reply.voyageWaitTimedOut == true
                ? "décision maison non rendue à temps, allumé quand même"
                : "décision maison en \(String(format: "%.0f", reply.voyageWaitMs ?? 0)) ms"
            journal?.log("voyage : ALLUMÉ · sortie \(exit) · par l'extension · \(how)")
        }
    }

    func setVoyageWanted(_ wanted: Bool) {
        voyageWanted = wanted
        UserDefaults.standard.set(wanted, forKey: "voyageWanted")
        journal?.log("voyage : \(wanted ? "demandé" : "éteint à la main")")
        if !wanted { setVoyageExit(.relay, reason: "mode éteint") }
    }

    /// Change la sortie voulue et la mémorise ; l'app la fait appliquer (`AppModel.reconcileVoyage`).
    func setVoyageExit(_ exit: VoyageExit, reason: String) {
        guard exit != voyageExit else { return }
        voyageExit = exit
        UserDefaults.standard.set(exit.rawValue, forKey: "voyageExit")
        journal?.log("voyage : sortie \(exit == .home ? "Maison" : "Relais") voulue · \(reason)")
    }

    /// Envoie l'état voulu à l'extension. Rend l'erreur, ou nil.
    func sendVoyage(_ enabled: Bool) async -> String? {
        let exit = enabled ? voyageExit : .relay
        do {
            let result = try await send(.voyage(enabled, exit: exit))
            if let on = result.reply.voyage { voyageOn = on }
            let wasPending = voyagePending
            if let recognized = result.reply.homeRecognized { noteHomeRecognized(recognized, wasPending: wasPending, waitMs: result.reply.voyageWaitMs) }
            noteVoyagePending(result.reply)
            voyageExitApplied = result.reply.voyage == true ? (result.reply.voyageExit ?? .relay) : nil
            if voyagePending { return nil }
            journal?.log(String(format: "voyage : %@ · %@ · %@ · extension %.0f ms", enabled ? "ALLUMÉ" : "ÉTEINT",
                                enabled ? (exit == .home ? "sortie Maison" : "sortie Relais") : "sortie Relais",
                                result.reply.ok ? "appliqué" : "ÉCHEC \(result.reply.error ?? "?")", result.reply.providerElapsedMs ?? 0))
            return result.reply.ok ? nil : (result.reply.error ?? String(localized: "refusé par l'extension"))
        } catch {
            journal?.log("voyage : ÉCHEC \(error.localizedDescription)")
            return error.localizedDescription
        }
    }

    /// Consigne un CHANGEMENT d'état du split (commande ou décision automatique vue au status).
    private func noteSplit(_ new: Bool?, reason: String?, routes: [String]) {
        splitReason = reason ?? splitReason
        guard let new, new != splitRoutes else { return }
        let first = splitRoutes == nil
        splitRoutes = new
        guard !first else { return }
        journal?.log("routes: split \(new ? "ANNONCÉ" : "RETIRÉ") · \(reason ?? "?")")
        onRoute?(new, reason)
        appendSplitLine(epochMs: Int64(Date().timeIntervalSince1970 * 1000), enabled: new, ok: true,
                        providerMs: nil, roundtripMs: nil, routes: routes.joined(separator: " "), note: "observé : \(reason ?? "?")")
    }
    /// CSV des passages « route à chaud » (§7.4), ouvert au premier passage de la session.
    private(set) var splitLogURL: URL?

    /// Annonce ou retire à chaud les préfixes du split (spike §7.4). Chaque passage est horodaté
    /// dans `split-<horodatage>.csv`, à croiser avec la capture de `scripts/measure.sh`.
    @discardableResult
    func setSplitRoutes(_ enabled: Bool) async -> Roundtrip? {
        let commandEpochMs = Int64(Date().timeIntervalSince1970 * 1000)
        do {
            let result = try await send(.splitRoutes(enabled))
            let routes = result.reply.routes?.joined(separator: " ") ?? ""
            if result.reply.ok {
                splitRoutes = result.reply.splitRoutes ?? enabled
                if let mode = result.reply.mode { routeMode = mode }
                splitReason = "imposé à la main (banc)"
                journal?.log(String(format: "routes: split %@ · extension %.1f ms · aller-retour %.1f ms · annoncées : %@",
                                    enabled ? "ANNONCÉ" : "RETIRÉ", result.reply.providerElapsedMs ?? 0, result.roundtripMs, routes))
                lastError = nil
            } else {
                journal?.log("routes: ÉCHEC split \(enabled ? "on" : "off") : \(result.reply.error ?? "?")")
                lastError = result.reply.error
            }
            appendSplitLine(epochMs: commandEpochMs, enabled: enabled, ok: result.reply.ok,
                            providerMs: result.reply.providerElapsedMs, roundtripMs: result.roundtripMs,
                            routes: routes, note: result.reply.error ?? "commande splitRoutes")
            return result
        } catch {
            fail("routes : \(error.localizedDescription)", shown: String(localized: "routes : \(error.localizedDescription)"))
            return nil
        }
    }

    /// Une ligne par passage : commande du banc, ou décision automatique observée au status (alors
    /// sans durées, et datée à 5 s près ; l'heure exacte est dans le journal de l'extension).
    private func appendSplitLine(epochMs: Int64, enabled: Bool, ok: Bool, providerMs: Double?, roundtripMs: Double?, routes: String, note: String) {
        let url: URL
        if let splitLogURL {
            url = splitLogURL
        } else {
            let stamp = ISO8601DateFormatter.fileStamp.string(from: Date())
            url = SwitchProtocolRunner.outputDirectory.appendingPathComponent("split-\(stamp).csv")
            try? "ts_utc,epoch_ms,enabled,ok,provider_ms,roundtrip_ms,routes,note\n".write(to: url, atomically: true, encoding: .utf8)
            splitLogURL = url
        }
        let fields = [
            ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: Double(epochMs) / 1000)),
            String(epochMs),
            enabled ? "1" : "0",
            ok ? "1" : "0",
            providerMs.map { String(format: "%.1f", $0) } ?? "",
            roundtripMs.map { String(format: "%.1f", $0) } ?? "",
            routes,
            note.replacingOccurrences(of: ",", with: ";").replacingOccurrences(of: "\n", with: " "),
        ]
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data((fields.joined(separator: ",") + "\n").utf8))
        }
    }

    @discardableResult
    func refreshStatus() async -> TunnelStatus? {
        do {
            let result = try await send(.status)
            lastStatus = result.reply.status
            voyageOn = result.reply.voyage
            let wasPending = voyagePending
            noteHomeRecognized(result.reply.homeRecognized, wasPending: wasPending, waitMs: result.reply.voyageWaitMs)
            noteVoyagePending(result.reply)
            voyageExitApplied = result.reply.voyage == true ? (result.reply.voyageExit ?? .relay) : nil
            noteSplit(result.reply.splitRoutes, reason: result.reply.reason, routes: [])
            if !result.reply.ok { lastError = result.reply.error }
            return result.reply.status
        } catch {
            if isRunning { fail("status : \(error.localizedDescription)", shown: String(localized: "status : \(error.localizedDescription)")) }
            return nil
        }
    }

    // MARK: - Privé

    private func observeStatus() {
        statusTask?.cancel()
        guard let connection = manager?.connection else { return }
        status = connection.status
        statusTask = Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(named: .NEVPNStatusDidChange, object: connection) {
                guard let self else { return }
                let new = connection.status
                if new != self.status {
                    self.status = new
                    self.journal?.log("tunnel: état → \(new.label)")
                    if new == .connected {
                        // Le profil d'abord : une montée par le système (mise à jour de l'extension,
                        // ouverture de session) lit celui de la configuration, peut-être ancien.
                        await self.applySiteProfile(self.siteProfile)
                        // Le mode mémorisé s'applique à chaque montée (l'extension démarre en automatique).
                        await self.setRouteMode(self.routeMode)
                        await self.refreshStatus()
                    }
                    if new == .disconnected {
                        self.lastStatus = nil; self.splitRoutes = nil; self.splitReason = nil
                        self.voyageOn = nil; self.homeRecognized = nil; self.voyageExitApplied = nil; self.voyagePending = false
                    }
                }
            }
        }
    }

    /// `message` part au journal, en français (I4) ; `shown` est l'erreur affichée, traduite. La
    /// description d'une erreur du système est déjà dans la langue de macOS.
    private func fail(_ message: String, shown: String) {
        lastError = shown
        journal?.log("erreur: \(message)")
    }

    private static func endpointHost(in config: String) -> String? {
        for line in config.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.lowercased().hasPrefix("endpoint"), let eq = trimmed.firstIndex(of: "=") else { continue }
            let value = trimmed[trimmed.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            // host:port ou [v6]:port
            if value.hasPrefix("["), let close = value.firstIndex(of: "]") {
                return String(value[value.index(after: value.startIndex)..<close])
            }
            if let colon = value.lastIndex(of: ":") { return String(value[..<colon]) }
            return value
        }
        return nil
    }
}

extension RouteMode {
    var label: String {
        switch self {
        case .automatic: return "Automatique"
        case .alwaysHub: return "Toujours par le hub"
        case .neverHub: return "Jamais par le hub"
        }
    }
}

extension NEVPNStatus {
    var label: String {
        switch self {
        case .invalid: return "invalide (pas de configuration)"
        case .disconnected: return "arrêté"
        case .connecting: return "démarrage"
        case .connected: return "monté"
        case .reasserting: return "reconnexion"
        case .disconnecting: return "arrêt"
        @unknown default: return "inconnu"
        }
    }
}
