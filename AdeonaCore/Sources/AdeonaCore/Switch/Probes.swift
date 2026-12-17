// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — sondes de la bascule (CDC §7.1), sous forme de protocoles : la logique de
// SwitchGuard se teste sans réseau, les implémentations Darwin vivent dans DarwinProbes.swift.

import Foundation

/// Résultat du contrôle de route vers l'endpoint par une interface donnée.
public enum RouteCheck: Sendable, Equatable {
    case ok
    /// `errno` de `setsockopt(IP_BOUND_IF)` ou de `connect()` : ENXIO (interface absente),
    /// ENETUNREACH, EHOSTUNREACH, EADDRNOTAVAIL…
    case unreachable(errno: Int32)
    case failed(String)
}

@MainActor
public protocol RouteProbing: Sendable {
    /// Rapide et sans émission : une socket UDP liée à l'interface, `connect()` vers l'endpoint.
    func check(endpoint: Endpoint, interfaceIndex: UInt32) async -> RouteCheck
}

@MainActor
public protocol EchoProbing: Sendable {
    /// Un écho ICMP vers `host` ; par `interfaceIndex` si fourni, sinon par la table de routage.
    /// Rend le RTT en millisecondes, ou `nil` sans réponse dans le délai.
    func echo(to host: String, interfaceIndex: UInt32?, timeout: Duration) async -> Double?
}

@MainActor
public protocol TunnelPinning: Sendable {
    /// Épingle les sockets du tunnel sur `interfaceIndex` (0 = désépingler).
    /// Rend `nil` en cas de succès, sinon le message d'erreur de l'extension.
    func pin(interfaceIndex: UInt32) async -> String?
}

@MainActor
public protocol InterfaceTrafficProbing: Sendable {
    /// Octets sortis par l'interface depuis son démarrage (compteur du noyau), ou `nil`.
    func outputBytes(interfaceIndex: UInt32) async -> UInt64?
}

/// Issue d'une vérification après épinglage.
public enum VerifyResult: Sendable, Equatable {
    /// Trafic revenu par le tunnel ET sorti par l'interface visée ; délai jusqu'à la réponse.
    case ok(ms: Double)
    /// Rien n'est revenu par le tunnel dans le budget.
    case noReply
    /// Du trafic est revenu, mais rien n'est sorti par l'interface visée : le tunnel est resté
    /// ailleurs (cas vécu le 30/11 : épinglage accepté sans effet).
    case wrongInterface
}

@MainActor
public protocol TunnelVerifying: Sendable {
    /// Attend du trafic revenu par le tunnel, sorti par `interfaceIndex` (0 = pas de contrôle
    /// d'interface : tunnel non épinglé, la route par défaut décide).
    func verify(budget: Duration, through interfaceIndex: UInt32) async -> VerifyResult
}

/// Vérification §7.1 étape 3 : échos ICMP vers l'adresse tunnel du hub, lancés à intervalle
/// régulier pendant tout le budget. Une réponse ne suffit pas : il faut aussi que le compteur
/// d'octets sortants de l'interface visée ait avancé d'au moins un paquet tunnelisé. Sur
/// l'interface principale, d'autres flux font aussi avancer ce compteur : c'est un indice
/// fort, pas une preuve.
@MainActor
public final class TunnelEchoVerifier: TunnelVerifying {
    private let echo: EchoProbing
    private let tunnelHost: String
    private let traffic: InterfaceTrafficProbing?
    private let minimumBytes: UInt64
    private let interval: Duration

    /// `minimumBytes` : un écho ICMP tunnelisé fait plus de 100 octets (IP + UDP + en-tête
    /// WireGuard + paquet intérieur).
    public init(
        echo: EchoProbing,
        tunnelHost: String,
        traffic: InterfaceTrafficProbing? = nil,
        minimumBytes: UInt64 = 100,
        interval: Duration = .milliseconds(200)
    ) {
        self.echo = echo
        self.tunnelHost = tunnelHost
        self.traffic = traffic
        self.minimumBytes = minimumBytes
        self.interval = interval
    }

    public func verify(budget: Duration, through interfaceIndex: UInt32) async -> VerifyResult {
        let start = ContinuousClock.now
        let checkInterface = traffic != nil && interfaceIndex != 0
        let before = checkInterface ? await traffic?.outputBytes(interfaceIndex: interfaceIndex) : nil
        var offsets: [Duration] = []
        var offset = Duration.zero
        while offset < budget {
            offsets.append(offset)
            offset += interval
        }
        var sawReply = false
        let result: Double? = await withTaskGroup(of: Double?.self) { group in
            for offset in offsets {
                group.addTask { await self.probe(after: offset, start: start, budget: budget) }
            }
            for await reply in group {
                guard let reply else { continue }
                sawReply = true
                if await self.carried(interfaceIndex, since: before, check: checkInterface) {
                    group.cancelAll()
                    return reply
                }
            }
            return nil
        }
        if let result { return .ok(ms: result) }
        return sawReply ? .wrongInterface : .noReply
    }

    /// Le compteur de l'interface a-t-il avancé d'au moins `minimumBytes` depuis `before` ?
    private func carried(_ interfaceIndex: UInt32, since before: UInt64?, check: Bool) async -> Bool {
        guard check else { return true }
        guard let before, let after = await traffic?.outputBytes(interfaceIndex: interfaceIndex) else { return false }
        return Self.delta(from: before, to: after) >= minimumBytes
    }

    /// Écart entre deux lectures d'un compteur qui peut repasser par zéro (`if_data` : 32 bits).
    static func delta(from before: UInt64, to after: UInt64) -> UInt64 {
        after >= before ? after - before : after + (UInt64(UInt32.max) + 1) - before
    }

    /// Un écho lancé `offset` après le début ; rend le délai depuis `start` si la réponse arrive
    /// avant la fin du budget.
    private func probe(after offset: Duration, start: ContinuousClock.Instant, budget: Duration) async -> Double? {
        if offset > .zero { try? await Task.sleep(for: offset) }
        if Task.isCancelled { return nil }
        let remaining = budget - (ContinuousClock.now - start)
        if remaining <= .zero { return nil }
        let rtt = await echo.echo(to: tunnelHost, interfaceIndex: nil, timeout: remaining)
        if rtt == nil { return nil }
        return (ContinuousClock.now - start).milliseconds
    }
}

extension Duration {
    /// Durée en millisecondes (flottant).
    public var milliseconds: Double {
        let c = components
        return Double(c.seconds) * 1000 + Double(c.attoseconds) / 1e15
    }
}
