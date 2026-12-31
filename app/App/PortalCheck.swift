// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — mode Voyage, T5 : le portail captif du réseau est-il passé ?
// Appelé AVANT d'allumer le mode, donc quand la page d'Apple sort encore en direct par le réseau
// de l'hôtel : c'est bien ce réseau qu'on interroge.
// Le portail d'une interface de repli est aussi testé mode Voyage
// ALLUMÉ, par une connexion liée à cette interface (`BoundPortalProbe`).

import Foundation
import AdeonaCore
import Network

enum PortalCheck {
    /// Ce qui bloque, en clair : `shown` pour l'interface (traduit), `logged` pour le journal (en
    /// français, I4).
    struct Blocked: Sendable {
        var shown: String
        var logged: String
    }

    /// `nil` = portail passé ; sinon ce qui bloque.
    static func blocked() async -> Blocked? {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 6
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        do {
            let (data, response) = try await session.data(from: Voyage.portalURL)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let body = String(decoding: data, as: UTF8.self)
            return Voyage.portalOpen(status: status, body: body) ? nil
                : Blocked(shown: String(localized: "page du réseau à la place de celle d'Apple"),
                          logged: "page du réseau à la place de celle d'Apple")
        } catch {
            return Blocked(shown: String(localized: "pas de réponse d'Apple : \(error.localizedDescription)"),
                           logged: "pas de réponse d'Apple : \(error.localizedDescription)")
        }
    }
}

/// Portail captif testé PAR une interface : la connexion est liée à l'interface
/// (`requiredInterface`), donc hors des routes du tunnel et du mode Voyage, comme la fenêtre de
/// macOS qui s'ouvre d'elle-même (même méthode que la preuve de la maison dans l'extension). En
/// HTTP simple : c'est ce que les portails interceptent ; une page d'Apple attendue = passé.
@MainActor
final class BoundPortalProbe: PortalChecking {
    static let timeout: TimeInterval = 4
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: AdeonaIDs.app + ".portal")
    private var interfaces: [UInt32: NWInterface] = [:]
    private let lister: InterfaceLister
    private let journal: Journal

    init(lister: InterfaceLister, journal: Journal) {
        self.lister = lister
        self.journal = journal
        monitor.pathUpdateHandler = { [weak self] path in
            let found = Dictionary(path.availableInterfaces.map { (UInt32($0.index), $0) }, uniquingKeysWith: { first, _ in first })
            Task { @MainActor in self?.interfaces = found }
        }
        monitor.start(queue: queue)
    }

    deinit { monitor.cancel() }

    /// Un Wi-Fi ordinaire : le partage de connexion de l'iPhone n'a pas de portail.
    func mayHavePortal(_ interface: UInt32) async -> Bool {
        guard let info = lister.infos.first(where: { $0.index == interface }) else { return false }
        return InterfaceKind.isWifi(displayName: info.displayName) && !info.kind.isMetered
    }

    func check(_ interface: UInt32) async -> PortalVerdict {
        let name = lister.infos.first { $0.index == interface }?.displayName ?? "l'interface \(interface)"
        guard let bound = interfaces[interface], let url = Voyage.portalURL.host else {
            journal.log("portail : « \(name) » inconnue du système, pas de test")
            return .noAnswer
        }
        let parameters = NWParameters.tcp
        parameters.requiredInterface = bound
        parameters.preferNoProxies = true
        let connection = NWConnection(host: NWEndpoint.Host(url), port: 80, using: parameters)
        let request = "GET \(Voyage.portalURL.path) HTTP/1.0\r\nHost: \(url)\r\nUser-Agent: CaptiveNetworkSupport\r\nConnection: close\r\n\r\n"
        let started = Date()
        let raw: Data? = await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
            let box = PortalReply()
            let finish: @Sendable (Data?) -> Void = { data in
                guard box.claim() else { return }
                connection.cancel()
                continuation.resume(returning: data)
            }
            @Sendable func receive() {
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, complete, error in
                    if let data { box.append(data) }
                    if complete || error != nil || box.size > 65_536 { finish(box.data) } else { receive() }
                }
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    connection.send(content: Data(request.utf8), completion: .contentProcessed { error in
                        if error != nil { finish(nil) } else { receive() }
                    })
                case .failed, .waiting: finish(nil)
                default: break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + Self.timeout) { finish(box.data.isEmpty ? nil : box.data) }
        }
        let ms = Int(Date().timeIntervalSince(started) * 1000)
        guard let raw, let split = raw.range(of: Data("\r\n\r\n".utf8)) else {
            journal.log("portail : test par « \(name) » sans réponse en \(ms) ms")
            return .noAnswer
        }
        let head = String(decoding: raw[..<split.lowerBound], as: UTF8.self)
        let status = head.split(separator: "\r\n").first.flatMap { Int($0.split(separator: " ").dropFirst().first ?? "") } ?? 0
        let body = String(decoding: raw[split.upperBound...], as: UTF8.self)
        let open = Voyage.portalOpen(status: status, body: body)
        journal.log("portail : test par « \(name) » en \(ms) ms · \(open ? "page d'Apple, pas de portail" : "HTTP \(status), page du réseau : portail à passer")")
        return open ? .open : .portal
    }
}

/// Réponse en cours de lecture, reprise une seule fois (état, réception et délai se croisent).
private final class PortalReply: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false
    private var buffer = Data()
    var data: Data { lock.withLock { buffer } }
    var size: Int { lock.withLock { buffer.count } }
    func append(_ more: Data) { lock.withLock { buffer.append(more) } }
    func claim() -> Bool {
        lock.withLock {
            if claimed { return false }
            claimed = true
            return true
        }
    }
}
