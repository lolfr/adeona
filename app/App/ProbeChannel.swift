// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — localisation de panne (F8), lot 3 : le canal MQTT vers les sondes. Cadrage
// du 08/12 (V2, et §7 : H1 à H4).
//
// L'app s'abonne en LECTURE SEULE aux sujets des sondes sur leur broker (TLS avec certificat
// client) : `[Probes]` du profil de site — broker, nom attendu, identité, préfixe des sujets. Sans
// cette section, le canal reste fermé. Les sondes y publient leurs mesures en messages retenus ;
// `ProbeBoard` (AdeonaCore, testé) en tire l'étage 2 du verdict.
//
//   - identité : celle du profil (`Identity`) dans le Trousseau de session, clé non extractible. Au premier
//     usage macOS demande l'accord de l'utilisateur ; refusé ou absent, le canal reste fermé et le
//     verdict fait sans les sondes (« indéterminé » là où il aurait tranché) ;
//   - le broker est vérifié contre l'autorité du homelab SEULE (fichier public
//     `~/Library/Application Support/Adeona/sondes-ca.pem`), pour son adresse ;
//   - hors de la maison, le broker ne se joint que par le tunnel : tunnel coupé, le canal se tait
//     et réessaie. Les mesures déjà lues vieillissent seules (`VerdictThresholds.probeFreshness`).
//
// Le protocole vit dans AdeonaCore (`MqttCodec`). Tout tourne sur la file principale.

import Foundation
import AdeonaCore
import Network
import Security

@Observable
@MainActor
final class ProbeChannel {
    enum State: Equatable {
        case off
        case connecting
        /// Abonné, mais aucune mesure reçue : rien ne prouve encore que le droit de lecture joue.
        case listening
        case connected
        case waiting(String)

        var label: String {
            switch self {
            case .off: return "arrêté"
            case .connecting: return "connexion"
            case .listening: return "abonné, aucune mesure reçue pour l'instant"
            case .connected: return "connecté, mesures reçues"
            case .waiting(let why): return "en attente · \(why)"
            }
        }

        /// Le même état pour l'interface, traduit (lot 2bis) ; `label` reste celui du journal (I4).
        /// La raison d'une attente est technique et vient du journal : elle n'est pas traduite.
        var displayLabel: String {
            switch self {
            case .off: return String(localized: "arrêté")
            case .connecting: return String(localized: "connexion")
            case .listening: return String(localized: "abonné, aucune mesure reçue pour l'instant")
            case .connected: return String(localized: "connecté, mesures reçues")
            case .waiting(let why): return String(localized: "en attente · \(why)")
            }
        }
    }

    // `ServerName` du profil : ce que le certificat du broker atteste, et que macOS exige de trouver
    // dans ses noms ALTERNATIFS (souvent l'adresse du broker, d'où son défaut). Un nom commun seul ne
    // suffit pas à macOS (essai du 09/12 : TLS -9808).
    static let keepAlive: UInt16 = 60

    private(set) var state: State = .off
    private(set) var board = ProbeBoard()
    /// `[Probes]` du profil de site ; `nil` : canal fermé.
    private(set) var settings: SiteProfile.Probes?
    /// Heure du dernier message reçu d'une sonde.
    private(set) var lastMessageAt: Date?

    @ObservationIgnored private var journal: Journal?
    @ObservationIgnored private var connection: NWConnection?
    @ObservationIgnored private var decoder = MqttDecoder()
    @ObservationIgnored private var pinger: Task<Void, Never>?
    @ObservationIgnored private var retry: Task<Void, Never>?
    @ObservationIgnored private var lastByteAt = ContinuousClock.now
    @ObservationIgnored private var failures = 0
    /// Numéro de la connexion en cours : les rappels d'une connexion abandonnée sont ignorés.
    @ObservationIgnored private var generation = 0

    static var authorityURL: URL? {
        AppFolders.support.appendingPathComponent("sondes-ca.pem")
    }

    /// Étage 2 du verdict, à l'instant.
    var sight: ProbeSight { board.sight(now: Date()) }

    func start(journal: Journal, settings: SiteProfile.Probes?) {
        guard state == .off else { return }
        self.journal = journal
        self.settings = settings
        board = ProbeBoard(targets: ProbeTargets(homeSite: settings?.homeSite ?? ProbeTargets.defaultHomeSite),
                           topics: settings?.topics ?? ProbeTargets.defaultTopics)
        connect()
    }

    /// Le profil a changé : repartir de zéro avec les nouveaux réglages (ou fermer le canal).
    func reconfigure(_ new: SiteProfile.Probes?) {
        guard new != settings, let journal else { return }
        stop()
        journal.log("sondes : réglages du profil changés · " + (new.map { "\($0.broker.text), sujets \($0.topics)" } ?? "plus de [Probes], canal fermé"))
        start(journal: journal, settings: new)
    }

    func stop() {
        retry?.cancel()
        retry = nil
        close()
        state = .off
    }

    // MARK: - Connexion

    private func connect() {
        guard let settings else {
            retry?.cancel()
            setState(.waiting("pas de [Probes] dans le profil de site"))
            return
        }
        guard let anchors = Self.loadAuthority() else {
            wait("autorité du homelab illisible (sondes-ca.pem)", seconds: 300)
            return
        }
        guard let identity = Self.loadIdentity(named: settings.identity) else {
            wait("identité « \(settings.identity) » absente du Trousseau, ou accès refusé", seconds: 300)
            return
        }
        generation += 1
        let current = generation
        decoder = MqttDecoder()
        setState(.connecting)

        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_set_local_identity(options, identity)
        sec_protocol_options_set_verify_block(options, { _, trust, complete in
            complete(Self.trusts(sec_trust_copy_ref(trust).takeRetainedValue(), anchors: anchors, serverName: settings.serverName))
        }, .main)

        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = 8
        guard let port = NWEndpoint.Port(rawValue: settings.broker.port) else { return }
        let connection = NWConnection(host: NWEndpoint.Host(settings.broker.host), port: port, using: NWParameters(tls: tls, tcp: tcp))
        self.connection = connection
        connection.stateUpdateHandler = { [weak self] update in
            MainActor.assumeIsolated { self?.connectionChanged(update, generation: current) }
        }
        connection.start(queue: .main)
    }

    private func connectionChanged(_ update: NWConnection.State, generation current: Int) {
        guard current == generation else { return }
        switch update {
        case .ready:
            guard let settings else { return }
            send(MqttEncoder.connect(clientId: settings.identity, keepAlive: Self.keepAlive))
            lastByteAt = .now
            receive(generation: current)
        case .failed(let error):
            lost("connexion impossible : \(Self.describe(error))")
        case .waiting(let error):
            // Pas de route (tunnel coupé hors de la maison) : on n'attend pas indéfiniment ici.
            lost("broker injoignable : \(Self.describe(error))")
        default:
            break
        }
    }

    private func receive(generation current: Int) {
        connection?.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            MainActor.assumeIsolated {
                guard let self, current == self.generation else { return }
                if let data, !data.isEmpty {
                    self.lastByteAt = .now
                    do {
                        for packet in try self.decoder.feed(data) { self.handle(packet) }
                    } catch {
                        self.lost("réponse illisible du broker")
                        return
                    }
                }
                if let error {
                    self.lost("connexion perdue : \(Self.describe(error))")
                } else if isComplete {
                    self.lost("connexion fermée par le broker")
                } else {
                    self.receive(generation: current)
                }
            }
        }
    }

    private func handle(_ packet: MqttPacket) {
        switch packet {
        case .connack(_, let code):
            guard code == 0 else {
                lost("connexion refusée par le broker (code \(code))", seconds: 300)
                return
            }
            send(MqttEncoder.subscribe(packetId: 1, topics: [board.topicFilter]))
        case .suback(_, let codes):
            guard codes.allSatisfy({ $0 != 0x80 }) else {
                lost("abonnement refusé par le broker (droit de lecture absent)", seconds: 300)
                return
            }
            failures = 0
            setState(.listening)
            startPinging()
        case .publish(let topic, let payload, _, _, let packetId):
            if let packetId { send(MqttEncoder.puback(packetId: packetId)) }
            if board.note(topic: topic, payload: payload) {
                lastMessageAt = Date()
                setState(.connected)
            } else {
                // Résumés de l'historique (lot 5) : ils ne prouvent pas que les sondes mesurent,
                // donc ils ne font pas passer le canal à « connecté ».
                board.noteHistory(topic: topic, payload: payload)
            }
        case .pingresp, .other:
            break
        }
    }

    private func startPinging() {
        pinger?.cancel()
        let current = generation
        pinger = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Int(Self.keepAlive) / 2))
                guard let self, !Task.isCancelled, current == self.generation else { return }
                // Rien reçu depuis une période et demie, pas même la réponse au dernier battement.
                if ContinuousClock.now - self.lastByteAt > .seconds(Int(Self.keepAlive) * 3 / 2) {
                    self.lost("broker muet")
                    return
                }
                self.send(MqttEncoder.pingreq)
            }
        }
    }

    private func send(_ data: Data) {
        connection?.send(content: data, completion: .contentProcessed { _ in })
    }

    // MARK: - Pertes et reprises

    private func close() {
        generation += 1
        pinger?.cancel()
        pinger = nil
        connection?.cancel()
        connection = nil
    }

    /// Connexion perdue : nouvel essai après 10 s, 20 s, 40 s, puis toutes les 60 s.
    private func lost(_ why: String, seconds: Int? = nil) {
        close()
        failures += 1
        wait(why, seconds: seconds ?? min(10 * (1 << min(failures - 1, 3)), 60))
    }

    private func wait(_ why: String, seconds: Int) {
        setState(.waiting(why))
        retry?.cancel()
        retry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard let self, !Task.isCancelled, case .waiting = self.state else { return }
            self.connect()
        }
    }

    /// Une ligne au journal par changement, pas par essai : hors de la maison sans tunnel, le
    /// canal réessaie toutes les minutes pour la même raison.
    private func setState(_ new: State) {
        guard new != state else { return }
        // « connexion » entre deux attentes identiques n'apprend rien.
        if new != .connecting { journal?.log("sondes : \(new.label)") }
        state = new
    }

    // MARK: - Trousseau et autorité

    /// L'identité dont le certificat a pour nom commun `name` (`[Probes] Identity`), et aucune autre.
    /// ⚠️ Essai du 09/12 : une recherche par `kSecAttrLabel` a rendu une AUTRE identité du
    /// Trousseau (« pet »), et l'app s'est connectée au broker sous ce nom-là. On liste donc
    /// toutes les identités et on compare le nom commun du certificat, lu sur la pièce.
    private static func loadIdentity(named wanted: String) -> sec_identity_t? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassIdentity,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnRef as String: true,
        ]
        var found: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &found) == errSecSuccess,
              let identities = found as? [SecIdentity] else { return nil }
        for identity in identities {
            var certificate: SecCertificate?
            guard SecIdentityCopyCertificate(identity, &certificate) == errSecSuccess, let certificate else { continue }
            var name: CFString?
            guard SecCertificateCopyCommonName(certificate, &name) == errSecSuccess,
                  (name as String?) == wanted else { continue }
            return sec_identity_create(identity)
        }
        return nil
    }

    /// Certificats d'autorité du fichier PEM (public).
    private static func loadAuthority() -> [SecCertificate]? {
        guard let url = authorityURL, let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let certificates = text.components(separatedBy: "-----BEGIN CERTIFICATE-----").dropFirst().compactMap { block -> SecCertificate? in
            let body = block.components(separatedBy: "-----END CERTIFICATE-----").first ?? ""
            guard let der = Data(base64Encoded: body, options: .ignoreUnknownCharacters) else { return nil }
            return SecCertificateCreateWithData(nil, der as CFData)
        }
        return certificates.isEmpty ? nil : certificates
    }

    /// Le certificat présenté descend-il de l'autorité du homelab, sous le nom attendu ? Les
    /// autorités publiques du système ne comptent pas.
    private static func trusts(_ trust: SecTrust, anchors: [SecCertificate], serverName: String) -> Bool {
        SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, serverName as CFString))
        SecTrustSetAnchorCertificates(trust, anchors as CFArray)
        SecTrustSetAnchorCertificatesOnly(trust, true)
        return SecTrustEvaluateWithError(trust, nil)
    }

    private static func describe(_ error: NWError) -> String {
        switch error {
        case .tls(let status): return "TLS \(status) (\(SecCopyErrorMessageString(status, nil) as String? ?? "?"))"
        case .posix(let code): return String(cString: strerror(code.rawValue))
        default: return error.localizedDescription
        }
    }
}
