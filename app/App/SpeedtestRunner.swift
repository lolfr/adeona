// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — test de débit (F6) : l'exécution (cadrage du 12/12).
// Le plan, le calcul, les serveurs, la découverte Netflix et le texte sont dans AdeonaCore
// (`Speedtest.swift`, `SpeedtestTargets.swift`, testés) ; ce fichier ouvre les connexions.
//
// Trois natures (12/12) :
// - Cloudflare et Netflix : chaque connexion est LIÉE à l'interface choisie (`requiredInterface`),
//   comme les sondes. On mesure ce lien-là, en direct, même mode Voyage allumé (D-T6, écart noté au
//   cadrage). La découverte des caches Netflix passe aussi par cette interface : Netflix choisit
//   ses caches d'après l'adresse qui le contacte.
// - Tunnel : vers le serveur du hub (`[Hub] Speedtest` du profil de site), SANS liaison à une interface : la route du
//   hub passe par le tunnel, c'est ce chemin qu'on mesure. Plafond éventuel : `[Hub] SpeedtestCeiling`.
//
// HTTP écrit à la main sur Network.framework : URLSession ne sait pas se lier à une interface. Une
// requête par connexion (`Connection: close`) ; une connexion finie est relancée tant qu'il reste du
// temps et du plafond. Montée : les octets comptent quand Network.framework les a pris
// (`contentProcessed`), un peu avant d'être sur le fil ; la première seconde écartée absorbe l'écart.

import Foundation
import Network
import AdeonaCore

final class SpeedtestRunner: @unchecked Sendable {
    private let queue = DispatchQueue(label: AdeonaIDs.app + ".speedtest", qos: .userInitiated)

    /// Début de l'étape qui nomme les caches Netflix trouvés : l'app la reporte au journal.
    /// Les étapes s'affichent pendant le test : elles sont traduites (lot 2bis). Les raisons d'un
    /// échec, elles, sont gardées avec le résultat et écrites au journal : en français (I4).
    static var netflixServersPrefix: String { String(localized: "Serveurs Netflix : ") }

    /// Le test complet : serveurs, RTT à vide, descente (RTT en charge), montée si la nature la permet.
    /// `interfaceName` : l'interface à laquelle se lier ; `nil` pour le tunnel (route ordinaire).
    /// `hub` : `[Hub] Speedtest` du profil de site, pour le chemin du tunnel.
    func run(nature: SpeedtestNature, interfaceName: String?, service: String, kind: InterfaceKind, plan: SpeedtestPlan,
             hub: SiteProfile.Endpoint?, phase: @escaping @Sendable (String) -> Void) async -> SpeedtestResult {
        let started = Date()
        func failed(_ why: String) -> SpeedtestResult {
            SpeedtestResult(at: started, service: service, kind: kind, nature: nature, downMbps: nil, upMbps: nil,
                            downBytes: 0, upBytes: 0, idleRttMs: nil, loadedRttMs: nil, failure: why)
        }

        var interface: NWInterface?
        if let interfaceName {
            guard let found = await Self.interface(named: interfaceName) else { return failed("interface \(interfaceName) absente") }
            interface = found
        }

        let targets: [SpeedtestTarget]
        switch nature {
        case .publicInternet: targets = [.cloudflare]
        case .tunnelPath:
            guard let hub else { return failed("pas de serveur de débit du hub dans le profil ([Hub] Speedtest)") }
            targets = [.hub(hub)]
        case .netflix:
            phase(String(localized: "Recherche des serveurs Netflix…"))
            switch await discoverNetflix(interface: interface) {
            case .success(let found): targets = found
            case .failure(let why): return failed("référence Netflix indisponible : \(why.text)")
            }
            let cities = Array(Set(targets.compactMap(\.location))).sorted()
            if !cities.isEmpty { phase(Self.netflixServersPrefix + cities.joined(separator: ", ")) }
        }

        phase(String(localized: "RTT à vide…"))
        var idle: [Double] = []
        for _ in 0..<3 {
            if let rtt = await connectRtt(targets[0], interface: interface) { idle.append(rtt) }
        }

        phase(String(localized: "Descente…"))
        let (down, downFailure, loaded) = await measure(direction: .down, targets: targets, interface: interface, plan: plan)

        var up = SpeedtestMeter()
        var upFailure: String?
        if targets[0].supportsUpload {
            phase(String(localized: "Montée…"))
            (up, upFailure, _) = await measure(direction: .up, targets: targets, interface: interface, plan: plan)
        }

        let failures = [downFailure.map { "descente : \($0)" }, upFailure.map { "montée : \($0)" }].compactMap { $0 }
        return SpeedtestResult(at: started, service: service, kind: kind, nature: nature,
                               downMbps: down.mbps(warmup: plan.warmup),
                               upMbps: targets[0].supportsUpload ? up.mbps(warmup: plan.warmup) : nil,
                               downBytes: down.total, upBytes: up.total,
                               idleRttMs: InterfaceScore.median(idle), loadedRttMs: InterfaceScore.median(loaded),
                               failure: failures.isEmpty ? nil : failures.joined(separator: " ; "))
    }

    // MARK: - Netflix

    struct DiscoveryError: Error { var text: String }

    /// Page de fast.com → script → jeton → API → caches. Chaque requête passe par l'interface mesurée.
    private func discoverNetflix(interface: NWInterface?) async -> Result<[SpeedtestTarget], DiscoveryError> {
        guard let page = await fetch(host: FastDiscovery.pageHost, path: "/", interface: interface),
              let script = FastDiscovery.scriptPath(inPage: String(decoding: page, as: UTF8.self)) else {
            return .failure(DiscoveryError(text: "page de fast.com illisible"))
        }
        guard let js = await fetch(host: FastDiscovery.pageHost, path: script, interface: interface),
              let token = FastDiscovery.token(inScript: String(decoding: js, as: UTF8.self)) else {
            return .failure(DiscoveryError(text: "jeton introuvable"))
        }
        guard let api = await fetch(host: FastDiscovery.apiHost, path: FastDiscovery.apiPath(token: token), interface: interface) else {
            return .failure(DiscoveryError(text: "API de fast.com injoignable"))
        }
        let targets = FastDiscovery.targets(inResponse: api)
        return targets.isEmpty ? .failure(DiscoveryError(text: "aucun serveur proposé")) : .success(targets)
    }

    /// Un GET HTTPS court (page, script, API) : corps d'une réponse 200, ou `nil`. HTTP/1.0 pour un
    /// corps non découpé ; 4 Mo au plus.
    private func fetch(host: String, path: String, interface: NWInterface?) async -> Data? {
        let connection = NWConnection(host: NWEndpoint.Host(host), port: 443,
                                      using: parameters(tls: true, interface: interface))
        let once = Once()
        let buffer = Buffer()
        return await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
            let finish: @Sendable (Bool) -> Void = { complete in
                guard once.claim() else { return }
                connection.cancel()
                continuation.resume(returning: complete ? Self.body200(buffer.data) : nil)
            }
            func receive() {
                connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { data, _, complete, error in
                    if let data { buffer.append(data) }
                    if buffer.data.count > 4 << 20 { return finish(false) }
                    if complete { return finish(true) }
                    if error != nil { return finish(false) }
                    receive()
                }
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    let head = "GET \(path) HTTP/1.0\r\nHost: \(host)\r\nUser-Agent: Adeona\r\nAccept: */*\r\nConnection: close\r\n\r\n"
                    connection.send(content: Data(head.utf8), completion: .contentProcessed { error in
                        if error != nil { finish(false) } else { receive() }
                    })
                case .failed, .waiting, .cancelled: finish(false)
                default: break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 10) { finish(false) }
        }
    }

    /// Le corps d'une réponse HTTP si son statut est 200.
    private static func body200(_ raw: Data) -> Data? {
        guard let split = raw.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: raw[..<split.lowerBound], as: UTF8.self)
        guard let status = head.split(separator: "\r\n").first, status.split(separator: " ").dropFirst().first == "200" else { return nil }
        return Data(raw[split.upperBound...])
    }

    // MARK: - Mesure

    private enum Direction { case down, up }

    private func parameters(tls: Bool, interface: NWInterface?) -> NWParameters {
        let parameters = tls ? NWParameters(tls: NWProtocolTLS.Options(), tcp: NWProtocolTCP.Options()) : NWParameters.tcp
        if let interface { parameters.requiredInterface = interface }
        parameters.preferNoProxies = true
        return parameters
    }

    /// Un sens : `flows` connexions en parallèle, réparties sur les serveurs, un compteur commun qui
    /// note chaque arrivée d'octets.
    private func measure(direction: Direction, targets: [SpeedtestTarget], interface: NWInterface?, plan: SpeedtestPlan) async
        -> (SpeedtestMeter, String?, [Double]) {
        let start = Date()
        let counter = ByteCounter(start: start)
        let failure = FirstFailure()
        let deadline = start.addingTimeInterval(plan.duration)
        let loaded = RttList()

        await withTaskGroup(of: Void.self) { group in
            for index in 0..<plan.flows {
                let target = targets[index % targets.count]
                group.addTask { [self] in
                    await self.flow(direction: direction, target: target, interface: interface, plan: plan, counter: counter,
                                    deadline: deadline, failure: failure)
                }
            }
            if direction == .down {
                // RTT en charge : une connexion TCP neuve toutes les 700 ms pendant la descente.
                group.addTask { [self] in
                    while Date() < deadline, counter.total < plan.capBytes {
                        if let rtt = await self.connectRtt(targets[0], interface: interface) { loaded.add(rtt) }
                        try? await Task.sleep(for: .milliseconds(700))
                    }
                }
            }
        }
        return (counter.meter, counter.total == 0 ? (failure.value ?? "aucun octet") : nil, loaded.values)
    }

    /// Un flux : des requêtes successives tant qu'il reste du temps et du plafond.
    private func flow(direction: Direction, target: SpeedtestTarget, interface: NWInterface?, plan: SpeedtestPlan,
                      counter: ByteCounter, deadline: Date, failure: FirstFailure) async {
        while Date() < deadline {
            let remaining = plan.capBytes - counter.total
            guard remaining > 0 else { return }
            let size = min(plan.requestBytes, remaining)
            let moved = await request(direction: direction, target: target, bytes: size, interface: interface, counter: counter,
                                      deadline: deadline, capBytes: plan.capBytes, failure: failure)
            if moved == 0 { return }   // refus, panne : on n'insiste pas en boucle serrée
        }
    }

    /// Une requête sur une connexion neuve. Rend les octets transférés.
    private func request(direction: Direction, target: SpeedtestTarget, bytes: Int, interface: NWInterface?,
                         counter: ByteCounter, deadline: Date, capBytes: Int, failure: FirstFailure) async -> Int {
        guard let port = NWEndpoint.Port(rawValue: target.port) else { return 0 }
        let connection = NWConnection(host: NWEndpoint.Host(target.host), port: port,
                                      using: parameters(tls: target.tls, interface: interface))
        let once = Once()
        let moved = MovedBytes()

        return await withCheckedContinuation { (continuation: CheckedContinuation<Int, Never>) in
            let finish: @Sendable () -> Void = {
                guard once.claim() else { return }
                connection.cancel()
                continuation.resume(returning: moved.value)
            }
            let stop: @Sendable () -> Bool = { Date() >= deadline || counter.total >= capBytes }

            func receive() {
                connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, complete, error in
                    if let data, !data.isEmpty {
                        counter.add(data.count)
                        moved.add(data.count)
                    }
                    if let error { failure.set("\(error)") }
                    if complete || error != nil || stop() { finish() } else { receive() }
                }
            }

            let chunk = Data(count: 256 * 1024)
            func send(remaining: Int) {
                guard remaining > 0, !stop() else {
                    // Corps entier envoyé : on attend la réponse du serveur, puis on ferme.
                    if remaining == 0 { receive() } else { finish() }
                    return
                }
                let piece = remaining >= chunk.count ? chunk : chunk.prefix(remaining)
                connection.send(content: piece, completion: .contentProcessed { error in
                    if let error {
                        failure.set("\(error)")
                        finish()
                        return
                    }
                    counter.add(piece.count)
                    moved.add(piece.count)
                    send(remaining: remaining - piece.count)
                })
            }

            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    let head: String
                    switch direction {
                    case .down:
                        head = "GET \(target.downPath(bytes: bytes)) HTTP/1.1\r\nHost: \(target.host)\r\n"
                            + "User-Agent: Adeona\r\nAccept: */*\r\nConnection: close\r\n\r\n"
                    case .up:
                        head = "POST \(target.upPath ?? "/__up") HTTP/1.1\r\nHost: \(target.host)\r\n"
                            + "User-Agent: Adeona\r\nContent-Type: application/octet-stream\r\n"
                            + "Content-Length: \(bytes)\r\nConnection: close\r\n\r\n"
                    }
                    connection.send(content: Data(head.utf8), completion: .contentProcessed { error in
                        if let error {
                            failure.set("\(error)")
                            finish()
                        } else if direction == .down {
                            receive()
                        } else {
                            send(remaining: bytes)
                        }
                    })
                case .failed(let error):
                    failure.set("\(error)")
                    finish()
                case .waiting(let error):
                    // Pas de route par cette interface, résolution impossible : inutile d'attendre.
                    failure.set("\(error)")
                    finish()
                case .cancelled:
                    finish()
                default:
                    break
                }
            }
            connection.start(queue: queue)
            // Garde : une connexion qui ne s'établit pas ne doit pas dépasser la fin du sens.
            queue.asyncAfter(deadline: .now() + max(1, deadline.timeIntervalSinceNow) + 1) { finish() }
        }
    }

    /// Durée d'établissement d'une connexion TCP vers le serveur : le RTT.
    private func connectRtt(_ target: SpeedtestTarget, interface: NWInterface?) async -> Double? {
        guard let port = NWEndpoint.Port(rawValue: target.port) else { return nil }
        let connection = NWConnection(host: NWEndpoint.Host(target.host), port: port,
                                      using: parameters(tls: false, interface: interface))
        let once = Once()
        let started = Date()
        return await withCheckedContinuation { (continuation: CheckedContinuation<Double?, Never>) in
            let finish: @Sendable (Double?) -> Void = { value in
                guard once.claim() else { return }
                connection.cancel()
                continuation.resume(returning: value)
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(Date().timeIntervalSince(started) * 1000)
                case .failed, .waiting: finish(nil)
                default: break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 3) { finish(nil) }
        }
    }

    /// L'interface du système par son nom BSD, d'après un premier relevé de chemin.
    static func interface(named name: String) async -> NWInterface? {
        let monitor = NWPathMonitor()
        let once = Once()
        return await withCheckedContinuation { (continuation: CheckedContinuation<NWInterface?, Never>) in
            let finish: @Sendable (NWInterface?) -> Void = { value in
                guard once.claim() else { return }
                monitor.cancel()
                continuation.resume(returning: value)
            }
            monitor.pathUpdateHandler = { path in finish(path.availableInterfaces.first { $0.name == name }) }
            monitor.start(queue: .global(qos: .userInitiated))
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) { finish(nil) }
        }
    }
}

// MARK: - Petits états partagés entre fils

/// Octets d'un sens, tous flux confondus. Chaque arrivée est notée avec son heure : le débit se
/// calcule jusqu'au DERNIER octet, pas jusqu'à la fin du temps imparti.
private final class ByteCounter: @unchecked Sendable {
    private let lock = NSLock()
    private let start: Date
    private var bytes = 0
    private var points = SpeedtestMeter()

    init(start: Date) { self.start = start }

    var total: Int { lock.withLock { bytes } }
    var meter: SpeedtestMeter { lock.withLock { points } }

    func add(_ count: Int) {
        lock.withLock {
            bytes += count
            points.note(at: Date().timeIntervalSince(start), total: bytes)
        }
    }
}

private final class MovedBytes: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes = 0
    var value: Int { lock.withLock { bytes } }
    func add(_ count: Int) { lock.withLock { bytes += count } }
}

private final class Buffer: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes = Data()
    var data: Data { lock.withLock { bytes } }
    func append(_ more: Data) { lock.withLock { bytes.append(more) } }
}

private final class RttList: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [Double] = []
    var values: [Double] { lock.withLock { list } }
    func add(_ value: Double) { lock.withLock { list.append(value) } }
}

/// La première cause d'échec d'un sens, pour le journal.
private final class FirstFailure: @unchecked Sendable {
    private let lock = NSLock()
    private var first: String?
    var value: String? { lock.withLock { first } }
    func set(_ text: String) { lock.withLock { if first == nil { first = text } } }
}

/// Une continuation ne reprend qu'une fois (état, réponse et délai peuvent se croiser).
private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false
    func claim() -> Bool {
        lock.withLock {
            if claimed { return false }
            claimed = true
            return true
        }
    }
}
