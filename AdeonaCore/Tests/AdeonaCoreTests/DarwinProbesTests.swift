// SPDX-License-Identifier: AGPL-3.0-or-later
// Sondes réelles, sur la boucle locale seulement : aucun paquet ne sort de la machine.

import Darwin
import Foundation
import Testing
@testable import AdeonaCore

@MainActor
struct DarwinProbesTests {
    var loopbackIndex: UInt32 { if_nametoindex("lo0") }

    @Test func checksumMatchesKnownVector() {
        // Écho ICMP type 8, id 0x0001, seq 0x0001, sans charge : somme 0xF7FD.
        #expect(icmpChecksum([8, 0, 0, 0, 0, 1, 0, 1]) == 0xF7FD)
    }

    /// Terrain du 02/12 : une adresse écrite en chiffres garde sa famille, quoi que le réseau de
    /// l'interface principale ferait dire à getaddrinfo (synthèse IPv6 sur un réseau NAT64).
    @Test func literalAddressKeepsItsFamily() {
        let v4 = SocketAddress(host: "198.51.100.1", port: 51820)
        #expect(v4?.family == AF_INET)
        #expect(v4?.length == socklen_t(MemoryLayout<sockaddr_in>.size))
        let v6 = SocketAddress(host: "2001:db8::1", port: 51820)
        #expect(v6?.family == AF_INET6)
        #expect(v6?.length == socklen_t(MemoryLayout<sockaddr_in6>.size))
    }

    @Test func literalAddressCarriesThePort() {
        let address = SocketAddress(literal: "198.51.100.1", port: 51820)
        let port = address?.withSockaddr { pointer, _ in
            pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt16(bigEndian: $0.pointee.sin_port) }
        }
        #expect(port == 51820)
    }

    @Test func aNameIsNotALiteral() {
        #expect(SocketAddress(literal: "localhost", port: 0) == nil)
        #expect(SocketAddress(literal: "198.51.100", port: 0) == nil)
    }

    @Test func routeOkThroughLoopback() async {
        let result = await DarwinRouteProbe().check(endpoint: Endpoint(host: "127.0.0.1", port: 51820), interfaceIndex: loopbackIndex)
        #expect(result == .ok)
    }

    @Test func routeRefusedForMissingInterface() async {
        let result = await DarwinRouteProbe().check(endpoint: Endpoint(host: "127.0.0.1", port: 51820), interfaceIndex: 1 << 20)
        #expect(result == .unreachable(errno: ENXIO))
    }

    @Test func echoAnswersOnLoopbackV4() async {
        let rtt = await DarwinEchoProbe().echo(to: "127.0.0.1", interfaceIndex: nil, timeout: .seconds(1))
        #expect(rtt != nil)
    }

    @Test func echoAnswersOnLoopbackV6() async {
        let rtt = await DarwinEchoProbe().echo(to: "::1", interfaceIndex: loopbackIndex, timeout: .seconds(1))
        #expect(rtt != nil)
    }

    @Test func echoTimesOutOnBlackhole() async {
        // 192.0.2.0/24 (TEST-NET-1) n'est jamais routé : pas de réponse, délai respecté.
        let start = ContinuousClock.now
        let rtt = await DarwinEchoProbe().echo(to: "192.0.2.1", interfaceIndex: loopbackIndex, timeout: .milliseconds(300))
        #expect(rtt == nil)
        #expect(ContinuousClock.now - start < .seconds(2))
    }
}

@MainActor
struct DarwinInterfaceCountersTests {
    /// Ce que la vérification lit en vrai : un datagramme UDP (WireGuard) fait avancer le compteur
    /// de sortie de son interface, sans délai (mesuré le 30/11 sur en0 et lo0). Un écho ICMP vers
    /// 127.0.0.1, lui, n'est pas compté sur lo0 : le test n'en dépend pas.
    /// Sauté sur les Mac virtuels de GitHub : leur lo0 ne compte pas ce qu'il émet (compteur resté à
    /// 0 pendant 10 s, CI du 16/12). Il tourne sur toute machine réelle.
    @Test(.disabled(if: ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true",
                    "Mac virtuel de GitHub : lo0 ne compte pas ses octets"))
    func loopbackCounterCountsUdpDatagram() async {
        let lo0 = if_nametoindex("lo0")
        let counters = DarwinInterfaceCounters()
        guard let before = await counters.outputBytes(interfaceIndex: lo0) else {
            Issue.record("compteur lo0 illisible")
            return
        }
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        defer { close(fd) }
        // Socket liée à l'interface, comme celles de WireGuard une fois épinglées. Sans liaison,
        // le trafic local vers 127.0.0.1 n'est pas compté sur lo0 (constaté le 30/11).
        #expect(bindSocket(fd, family: AF_INET, toInterface: lo0) == 0)
        var sin = sockaddr_in()
        sin.sin_family = sa_family_t(AF_INET)
        sin.sin_port = in_port_t(9).bigEndian
        inet_pton(AF_INET, "127.0.0.1", &sin.sin_addr)
        let payload = [UInt8](repeating: 0x41, count: 500)
        let sent = withUnsafePointer(to: &sin) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                sendto(fd, payload, payload.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        #expect(sent == payload.count)
        // lo0 ne met pas toujours son compteur à jour à la lecture immédiate (test instable le 30/11,
        // alors qu'en0 l'est sans délai) : relire jusqu'à 3 s (500 ms ne suffisaient pas : 3 échecs sur une dizaine de passes le 30/11 et le 01/12).
        var delta: UInt64 = 0
        for _ in 0..<300 {
            let after = await counters.outputBytes(interfaceIndex: lo0) ?? 0
            delta = TunnelEchoVerifier.delta(from: before, to: after)
            if delta >= UInt64(payload.count) { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(delta >= UInt64(payload.count))
    }

    @Test func unknownInterfaceHasNoCounter() async {
        #expect(await DarwinInterfaceCounters().outputBytes(interfaceIndex: 1 << 20) == nil)
    }
}
