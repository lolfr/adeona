// SPDX-License-Identifier: AGPL-3.0-or-later
// Tests de la bascule gardée (CDC §7.1) : sondes factices, aucune dépendance au réseau.

import Darwin
import Testing
@testable import AdeonaCore

@MainActor
final class FakeRoute: RouteProbing {
    var result: RouteCheck
    init(_ result: RouteCheck = .ok) { self.result = result }
    func check(endpoint: Endpoint, interfaceIndex: UInt32) async -> RouteCheck { result }
}

@MainActor
final class FakeEcho: EchoProbing {
    var rtt: Double?
    var calls: [(String, UInt32?)] = []
    /// Appelé à chaque écho : simule les octets que le paquet fait sortir.
    var onEcho: () -> Void = {}
    init(_ rtt: Double?) { self.rtt = rtt }
    func echo(to host: String, interfaceIndex: UInt32?, timeout: Duration) async -> Double? {
        calls.append((host, interfaceIndex))
        onEcho()
        return rtt
    }
}

@MainActor
final class FakeTunnel: TunnelPinning {
    var pins: [UInt32] = []
    var errors: [UInt32: String] = [:]
    func pin(interfaceIndex: UInt32) async -> String? {
        pins.append(interfaceIndex)
        return errors[interfaceIndex]
    }
}

/// Rend, dans l'ordre, les résultats de vérification fournis, et note l'interface demandée.
@MainActor
final class FakeVerifier: TunnelVerifying {
    var results: [VerifyResult]
    var throughs: [UInt32] = []
    init(_ results: [VerifyResult]) { self.results = results }
    var calls: Int { throughs.count }
    func verify(budget: Duration, through interfaceIndex: UInt32) async -> VerifyResult {
        defer { throughs.append(interfaceIndex) }
        return throughs.count < results.count ? results[throughs.count] : .noReply
    }
}

@MainActor
final class FakeTraffic: InterfaceTrafficProbing {
    var bytes: [UInt32: UInt64] = [:]
    func outputBytes(interfaceIndex: UInt32) async -> UInt64? { bytes[interfaceIndex] }
}

@MainActor
struct SwitchGuardTests {
    let endpoint = Endpoint(host: "203.0.113.7", port: 51820)

    func makeGuard(route: RouteCheck = .ok, echo: Double? = 40, verify: [VerifyResult], tunnel: FakeTunnel)
        -> (SwitchGuard, FakeVerifier) {
        let verifier = FakeVerifier(verify)
        let guardian = SwitchGuard(route: FakeRoute(route), echo: FakeEcho(echo), tunnel: tunnel, verifier: verifier)
        return (guardian, verifier)
    }

    @Test func refusedWhenNoRoute() async {
        let tunnel = FakeTunnel()
        let (guardian, verifier) = makeGuard(route: .unreachable(errno: ENETUNREACH), verify: [.ok(ms: 120)], tunnel: tunnel)
        let report = await guardian.switchTo(target: 22, from: 5, endpoint: endpoint)
        #expect(report.outcome == .refused)
        #expect(report.reason.contains("ENETUNREACH"))
        #expect(report.pinStartedAt == nil)
        #expect(tunnel.pins.isEmpty)
        #expect(verifier.calls == 0)
    }

    @Test func refusedWhenAllEchoesLost() async {
        let tunnel = FakeTunnel()
        let (guardian, _) = makeGuard(echo: nil, verify: [.ok(ms: 120)], tunnel: tunnel)
        let report = await guardian.switchTo(target: 22, from: 5, endpoint: endpoint)
        #expect(report.outcome == .refused)
        #expect(report.preflightRttMs.isEmpty)
        #expect(tunnel.pins.isEmpty)
    }

    @Test func committedWhenTrafficComesBackThroughTarget() async {
        let tunnel = FakeTunnel()
        let (guardian, verifier) = makeGuard(verify: [.ok(ms: 180)], tunnel: tunnel)
        let report = await guardian.switchTo(target: 22, from: 5, endpoint: endpoint)
        #expect(report.outcome == .committed)
        #expect(report.verifyMs == 180)
        #expect(report.preflightRttMs == [40, 40, 40])
        #expect(report.pinStartedAt != nil)
        #expect(tunnel.pins == [22])
        #expect(verifier.throughs == [22])
        #expect(report.rollbackMs == nil)
    }

    @Test func rolledBackWhenTargetSilentButPreviousWorks() async {
        let tunnel = FakeTunnel()
        let (guardian, verifier) = makeGuard(verify: [.noReply, .ok(ms: 150)], tunnel: tunnel)
        let report = await guardian.switchTo(target: 16, from: 5, endpoint: endpoint)
        #expect(report.outcome == .rolledBack)
        #expect(tunnel.pins == [16, 5])
        #expect(verifier.throughs == [16, 5])
        #expect(report.rollbackMs != nil)
    }

    /// Le cas du 30/11 : épinglage accepté sans effet, le trafic revient par l'ancienne interface.
    @Test func rolledBackWhenTrafficComesBackThroughWrongInterface() async {
        let tunnel = FakeTunnel()
        let (guardian, _) = makeGuard(verify: [.wrongInterface, .ok(ms: 30)], tunnel: tunnel)
        let report = await guardian.switchTo(target: 16, from: 5, endpoint: endpoint)
        #expect(report.outcome == .rolledBack)
        #expect(report.reason.contains("rien de sorti par l'interface 16"))
        #expect(tunnel.pins == [16, 5])
    }

    @Test func degradedWhenBothSilent() async {
        let tunnel = FakeTunnel()
        let (guardian, _) = makeGuard(verify: [.noReply, .noReply], tunnel: tunnel)
        let report = await guardian.switchTo(target: 16, from: 5, endpoint: endpoint)
        #expect(report.outcome == .degraded)
        #expect(tunnel.pins == [16, 5])
    }

    @Test func degradedWhenRollbackPinRefused() async {
        let tunnel = FakeTunnel()
        tunnel.errors[5] = "ENXIO"
        let (guardian, verifier) = makeGuard(verify: [.noReply, .ok(ms: 150)], tunnel: tunnel)
        let report = await guardian.switchTo(target: 16, from: 5, endpoint: endpoint)
        #expect(report.outcome == .degraded)
        #expect(report.reason.contains("ENXIO"))
        #expect(verifier.calls == 1)   // pas de vérification après un ré-épinglage refusé
    }

    @Test func pinFailedLeavesTunnelAlone() async {
        let tunnel = FakeTunnel()
        tunnel.errors[22] = "rc=-3"
        let (guardian, verifier) = makeGuard(verify: [.ok(ms: 120)], tunnel: tunnel)
        let report = await guardian.switchTo(target: 22, from: 5, endpoint: endpoint)
        #expect(report.outcome == .pinFailed)
        #expect(tunnel.pins == [22])
        #expect(verifier.calls == 0)
    }

    @Test func rollbackFromUnpinnedGoesBackToUnpinned() async {
        let tunnel = FakeTunnel()
        let (guardian, verifier) = makeGuard(verify: [.noReply, .ok(ms: 90)], tunnel: tunnel)
        let report = await guardian.switchTo(target: 16, from: 0, endpoint: endpoint)
        #expect(report.outcome == .rolledBack)
        #expect(tunnel.pins == [16, 0])
        #expect(verifier.throughs == [16, 0])
    }

    @Test func preflightEchoesGoThroughTargetInterface() async {
        let tunnel = FakeTunnel()
        let echo = FakeEcho(40)
        let guardian = SwitchGuard(route: FakeRoute(), echo: echo, tunnel: tunnel, verifier: FakeVerifier([.ok(ms: 100)]))
        _ = await guardian.switchTo(target: 22, from: 5, endpoint: endpoint)
        #expect(echo.calls.count == 3)
        #expect(echo.calls.allSatisfy { $0.0 == "203.0.113.7" && $0.1 == 22 })
    }
}

@MainActor
struct TunnelEchoVerifierTests {
    @Test func succeedsOnFirstReplyWithoutInterfaceCheck() async {
        let echo = FakeEcho(30)
        let verifier = TunnelEchoVerifier(echo: echo, tunnelHost: "10.8.0.1", interval: .milliseconds(200))
        let result = await verifier.verify(budget: .seconds(2), through: 16)
        if case .ok = result {} else { Issue.record("attendu .ok, obtenu \(result)") }
        #expect(echo.calls.first?.0 == "10.8.0.1")
        #expect(echo.calls.first?.1 == nil)   // par la table de routage, donc par l'utun
    }

    @Test func noReplyWhenNothingComesBack() async {
        let echo = FakeEcho(nil)
        let verifier = TunnelEchoVerifier(echo: echo, tunnelHost: "10.8.0.1", interval: .milliseconds(100))
        let start = ContinuousClock.now
        let result = await verifier.verify(budget: .milliseconds(500), through: 16)
        #expect(result == .noReply)
        // Vraie horloge : les échos sont prévus à 0, 100… 400 ms, et ceux qu'une machine lente
        // n'a pas lancés avant la fin du budget ne partent pas (4 vus en local, 2 sur la CI de
        // GitHub, le 17/12). Ce qui compte : au moins un, jamais plus que prévu, budget tenu.
        #expect((1...5).contains(echo.calls.count))
        #expect(ContinuousClock.now - start < .seconds(2))
    }

    @Test func okWhenTargetCounterAdvances() async {
        let echo = FakeEcho(30)
        let traffic = FakeTraffic()
        traffic.bytes[16] = 1_000
        echo.onEcho = { traffic.bytes[16, default: 0] += 160 }
        let verifier = TunnelEchoVerifier(echo: echo, tunnelHost: "10.8.0.1", traffic: traffic, interval: .milliseconds(100))
        let result = await verifier.verify(budget: .milliseconds(500), through: 16)
        if case .ok = result {} else { Issue.record("attendu .ok, obtenu \(result)") }
    }

    @Test func wrongInterfaceWhenRepliesButTargetCounterStill() async {
        let echo = FakeEcho(25)
        let traffic = FakeTraffic()
        traffic.bytes[16] = 1_000
        traffic.bytes[5] = 9_000
        echo.onEcho = { traffic.bytes[5, default: 0] += 160 }   // le trafic sort par l'interface 5
        let verifier = TunnelEchoVerifier(echo: echo, tunnelHost: "10.8.0.1", traffic: traffic, interval: .milliseconds(100))
        let result = await verifier.verify(budget: .milliseconds(500), through: 16)
        #expect(result == .wrongInterface)
    }

    @Test func noInterfaceCheckWhenUnpinned() async {
        let echo = FakeEcho(25)
        let traffic = FakeTraffic()   // aucun compteur connu
        let verifier = TunnelEchoVerifier(echo: echo, tunnelHost: "10.8.0.1", traffic: traffic, interval: .milliseconds(100))
        let result = await verifier.verify(budget: .milliseconds(500), through: 0)
        if case .ok = result {} else { Issue.record("attendu .ok, obtenu \(result)") }
    }

    @Test func counterDeltaHandlesWrapAround() {
        #expect(TunnelEchoVerifier.delta(from: 100, to: 400) == 300)
        #expect(TunnelEchoVerifier.delta(from: UInt64(UInt32.max) - 50, to: 100) == 151)
    }
}
