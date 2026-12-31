// SPDX-License-Identifier: AGPL-3.0-or-later
// Tests de la surveillance continue (CDC §7.2) : sondes factices, tours appelés à la main.

import Testing
@testable import AdeonaCore

/// Rend, dans l'ordre, les RTT fournis (nil = écho perdu), puis `fallback`.
@MainActor
final class ScriptedEcho: EchoProbing {
    var script: [Double?]
    var fallback: Double?
    var calls = 0
    init(_ script: [Double?], then fallback: Double? = 30) {
        self.script = script
        self.fallback = fallback
    }
    func echo(to host: String, interfaceIndex: UInt32?, timeout: Duration) async -> Double? {
        defer { calls += 1 }
        return calls < script.count ? script[calls] : fallback
    }
}

@MainActor
final class FakeRebinder: TunnelRebinding {
    var error: String?
    var calls = 0
    init(error: String? = nil) { self.error = error }
    func rebind() async -> String? {
        calls += 1
        return error
    }
}

@MainActor
final class FakeSwitcher: TunnelSwitching {
    var outcomes: [UInt32: SwitchOutcome] = [:]
    var calls: [(UInt32, UInt32)] = []
    func switchTo(target: UInt32, from previous: UInt32) async -> SwitchOutcome {
        calls.append((target, previous))
        return outcomes[target] ?? .rolledBack
    }
}

@MainActor
final class FakeInterfaces: MonitorInterfaces {
    var current: UInt32
    var candidates: [UInt32]
    init(current: UInt32, candidates: [UInt32]) {
        self.current = current
        self.candidates = candidates
    }
    /// Interfaces devenues inutilisables (Wi-Fi coupé, câble retiré).
    var gone: Set<UInt32> = []
    func currentInterface() async -> UInt32 { current }
    func fallbackCandidates(excluding current: UInt32) async -> [UInt32] { candidates.filter { $0 != current } }
    func isUsable(_ interface: UInt32) async -> Bool { !gone.contains(interface) }
}

@MainActor
struct TunnelMonitorTests {
    @MainActor
    struct Rig {
        let monitor: TunnelMonitor
        let echo: ScriptedEcho
        let rebinder: FakeRebinder
        let verifier: FakeVerifier
        let switcher: FakeSwitcher
        let interfaces: FakeInterfaces
        var events: [MonitorEvent] { recorder.events }
        let recorder: EventRecorder
    }

    @MainActor
    final class EventRecorder {
        var events: [MonitorEvent] = []
    }

    func rig(echo script: [Double?], verify: [VerifyResult] = [], rebindError: String? = nil,
             mode: MonitorMode = .manual, current: UInt32 = 16, candidates: [UInt32] = [22, 5]) -> Rig {
        let echo = ScriptedEcho(script)
        let rebinder = FakeRebinder(error: rebindError)
        let verifier = FakeVerifier(verify)
        let switcher = FakeSwitcher()
        let interfaces = FakeInterfaces(current: current, candidates: candidates)
        let monitor = TunnelMonitor(
            echo: echo, tunnelHost: "10.8.0.1", rebinder: rebinder, verifier: verifier,
            switcher: switcher, interfaces: interfaces, mode: mode
        )
        let recorder = EventRecorder()
        monitor.onEvent = { recorder.events.append($0) }
        return Rig(monitor: monitor, echo: echo, rebinder: rebinder, verifier: verifier, switcher: switcher,
                   interfaces: interfaces, recorder: recorder)
    }

    func steps(_ monitor: TunnelMonitor, _ count: Int) async {
        for _ in 0..<count { await monitor.step() }
    }

    @Test func healthyTunnelStaysHealthy() async {
        let r = rig(echo: [20, 25, 30])
        await steps(r.monitor, 3)
        #expect(r.monitor.health == .healthy)
        #expect(r.monitor.lastRttMs == 30)
        #expect(r.events.isEmpty)
        #expect(r.monitor.nextDelay == .seconds(2))
    }

    @Test func belowThresholdIsOnlySuspect() async {
        let r = rig(echo: [nil, nil, 20])
        await steps(r.monitor, 2)
        #expect(r.monitor.health == .suspect(misses: 2))
        #expect(r.rebinder.calls == 0)
        await r.monitor.step()
        #expect(r.monitor.health == .healthy)
        #expect(r.monitor.consecutiveMisses == 0)
    }

    @Test func threeMissesThenRebindRepairs() async {
        let r = rig(echo: [nil, nil, nil], verify: [.ok(ms: 140)])
        await steps(r.monitor, 3)
        #expect(r.rebinder.calls == 1)
        #expect(r.verifier.throughs == [16])
        #expect(r.switcher.calls.isEmpty)
        #expect(r.monitor.health == .healthy)
        #expect(r.events.contains(.down(misses: 3)))
        #expect(r.events.contains(.rebound(ok: true, verifyMs: 140, reason: "trafic revenu après relance")))
        #expect(r.events.last == .recovered(by: "relance sur un nouveau port"))
    }

    @Test func followModeSwitchesWhenRebindFails() async {
        let r = rig(echo: [nil, nil, nil], verify: [.noReply], mode: .follow, current: 16, candidates: [22, 5, 16])
        r.switcher.outcomes = [22: .refused, 5: .committed]
        await steps(r.monitor, 3)
        #expect(r.switcher.calls.map(\.0) == [22, 5])
        #expect(r.switcher.calls.allSatisfy { $0.1 == 16 })
        #expect(r.monitor.health == .healthy)
        #expect(r.events.contains(.switched(to: 5, outcome: .committed)))
    }

    @Test func followModeTriesSwitchEvenIfRebindRefused() async {
        let r = rig(echo: [nil, nil, nil], rebindError: "invalidState", mode: .follow, candidates: [5])
        r.switcher.outcomes = [5: .committed]
        await steps(r.monitor, 3)
        #expect(r.verifier.calls == 0)
        #expect(r.switcher.calls.map(\.0) == [5])
        #expect(r.monitor.health == .healthy)
    }

    @Test func manualModeNeverSwitches() async {
        let r = rig(echo: [nil, nil, nil], verify: [.wrongInterface], mode: .manual)
        await steps(r.monitor, 3)
        #expect(r.rebinder.calls == 1)
        #expect(r.switcher.calls.isEmpty)
        #expect(r.monitor.health == .degraded)
    }

    @Test func lockedModeNeverSwitches() async {
        let r = rig(echo: [nil, nil, nil], verify: [.noReply], mode: .locked)
        await steps(r.monitor, 3)
        #expect(r.switcher.calls.isEmpty)
        #expect(r.monitor.health == .degraded)
    }

    @Test func degradedBacksOffThenResetsOnReply() async {
        let r = rig(echo: [nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, 25], verify: [.noReply])
        await steps(r.monitor, 3)
        #expect(r.monitor.health == .degraded)
        #expect(r.monitor.nextDelay == .seconds(2))
        var delays: [Duration] = []
        for _ in 0..<7 {
            await r.monitor.step()
            delays.append(r.monitor.nextDelay)
        }
        #expect(delays == [.seconds(4), .seconds(8), .seconds(16), .seconds(32), .seconds(60), .seconds(60), .seconds(60)])
        #expect(r.rebinder.calls == 1)   // pas de nouvelle relance en état dégradé
        await r.monitor.step()
        #expect(r.monitor.health == .healthy)
        #expect(r.monitor.nextDelay == .seconds(2))
        #expect(r.events.last == .recovered(by: "sonde"))
    }

    // MARK: - État dégradé : le repli est retenté (défaut D1 du 08/12)

    /// Réveil au Starbucks : aucun repli prêt à l'instant de la panne, l'iPhone arrive juste après.
    @Test func degradedSwitchesAsSoonAsAFallbackAppears() async {
        let r = rig(echo: [], verify: [.noReply], mode: .follow, current: 5, candidates: [])
        r.echo.fallback = nil
        await steps(r.monitor, 3)
        #expect(r.monitor.health == .degraded)
        #expect(r.switcher.calls.isEmpty)
        r.interfaces.candidates = [16]
        r.switcher.outcomes = [16: .committed]
        await r.monitor.step()
        #expect(r.switcher.calls.map(\.0) == [16])
        #expect(r.monitor.health == .healthy)
        #expect(r.events.last == .recovered(by: "bascule vers l'interface 16", interface: 16))
        #expect(r.monitor.nextDelay == .seconds(2))
    }

    /// Essai : l'iPhone en USB, refusé à la panne parce qu'il n'était pas encore prêt,
    /// répond quelques secondes après. Il est retenté à chaque tour de la sonde, qui s'espace.
    @Test func degradedRetriesTheRefusedFallbackAsTheProbeSpacesOut() async {
        let r = rig(echo: [], verify: [.noReply], mode: .follow, current: 5, candidates: [16])
        r.echo.fallback = nil
        r.switcher.outcomes = [16: .refused]
        await steps(r.monitor, 3)
        #expect(r.monitor.health == .degraded)
        #expect(r.switcher.calls.count == 1)
        await steps(r.monitor, 4)                  // la sonde s'espace : 4, 8, 16, 32 s
        #expect(r.switcher.calls.count == 5)
        #expect(r.monitor.health == .degraded)
        r.switcher.outcomes = [16: .committed]     // l'iPhone est prêt
        await r.monitor.step()
        #expect(r.switcher.calls.count == 6)
        #expect(r.monitor.health == .healthy)
        #expect(r.monitor.nextDelay == .seconds(2))
    }

    @Test func aChangedFallbackListRestartsTheShortDelay() async {
        let r = rig(echo: [], verify: [.noReply], mode: .follow, current: 5, candidates: [16])
        r.echo.fallback = nil
        r.switcher.outcomes = [16: .refused, 22: .refused]
        await steps(r.monitor, 6)
        #expect(r.monitor.nextDelay == .seconds(16))
        r.interfaces.candidates = [16, 22]
        await r.monitor.step()
        #expect(r.switcher.calls.map(\.0) == [16, 16, 16, 16, 16, 22])   // 16 retenté à chaque tour
        #expect(r.monitor.health == .degraded)
        #expect(r.monitor.nextDelay == .seconds(2))
    }

    @Test func degradedNeverSwitchesOutsideFollowMode() async {
        let r = rig(echo: [], verify: [.noReply], mode: .manual, current: 5, candidates: [])
        r.echo.fallback = nil
        await steps(r.monitor, 3)
        r.interfaces.candidates = [16]
        r.switcher.outcomes = [16: .committed]
        await steps(r.monitor, 8)
        await r.monitor.carrierLost()
        #expect(r.switcher.calls.isEmpty)
        #expect(r.monitor.health == .degraded)
    }

    @Test func anInterfaceChangeWhileDegradedRetriesAtOnce() async {
        let r = rig(echo: [], verify: [.noReply], mode: .follow, current: 5, candidates: [])
        r.echo.fallback = nil
        await steps(r.monitor, 3)
        r.interfaces.candidates = [16]
        r.switcher.outcomes = [16: .committed]
        await r.monitor.carrierLost()              // signal de changement d'interfaces, sans attendre le tour
        #expect(r.switcher.calls.map(\.0) == [16])
        #expect(r.monitor.health == .healthy)
    }

    // MARK: - Réveil au retour d'une interface

    /// iPhone en USB (22) porteur, mode Avion : porteur disparu, aucun repli, état dégradé ; la sonde
    /// s'espace jusqu'à 60 s.
    func degradedAt60s(mode: MonitorMode = .follow) async -> Rig {
        let r = rig(echo: [], mode: mode, current: 22, candidates: [])
        r.echo.fallback = nil
        r.interfaces.gone = [22]
        await r.monitor.carrierLost()
        #expect(r.monitor.health == .degraded)
        while r.monitor.nextDelay != .seconds(60) { await r.monitor.step() }
        return r
    }

    /// Joue les tours comme la boucle : rend le temps simulé écoulé jusqu'au rétablissement.
    func runUntilHealthy(_ r: Rig, maxSteps: Int = 10, beforeStep: (Int) -> Void = { _ in }) async -> Duration? {
        var elapsed = Duration.zero
        for index in 0..<maxSteps {
            beforeStep(index)
            await r.monitor.step()
            if r.monitor.health == .healthy { return elapsed }
            elapsed += r.monitor.nextDelay
        }
        return nil
    }

    @Test func returningCarrierProbesAtOnceAndRecoversWithinSixSeconds() async {
        for mode in [MonitorMode.follow, .manual] {
            let r = await degradedAt60s(mode: mode)
            let before = r.echo.calls
            r.interfaces.gone = []                      // mode Avion coupé : l'iPhone revient
            await r.monitor.carrierLost()
            #expect(r.events.last == .interfaceBack(interface: 22, appeared: false))
            #expect(r.monitor.nextDelay == .zero)       // la boucle ne dort pas : sonde tout de suite
            #expect(r.echo.calls == before)             // le signal ne sonde pas lui-même
            // Pas encore routable au 1er essai, répond au 2e (2 s après).
            let elapsed = await runUntilHealthy(r) { index in if index == 1 { r.echo.fallback = 30 } }
            #expect(elapsed == .seconds(2))
            #expect(r.monitor.health == .healthy)
            #expect(r.events.last == .recovered(by: "sonde après le retour de l'interface"))
            #expect(r.monitor.nextDelay == .seconds(2))
        }
    }

    @Test func appearingFallbackNotReadyYetIsRetriedInTheBurst() async {
        let r = await degradedAt60s()
        r.interfaces.candidates = [16]
        r.switcher.outcomes = [16: .refused]           // apparue, pas encore prête
        await r.monitor.carrierLost()
        #expect(r.switcher.calls.map(\.0) == [16])
        #expect(r.events.last == .interfaceBack(interface: 16, appeared: true))
        #expect(r.monitor.nextDelay == .zero)
        let elapsed = await runUntilHealthy(r) { index in if index == 1 { r.switcher.outcomes = [16: .committed] } }
        #expect(elapsed == .seconds(2))
        #expect(r.events.last == .recovered(by: "bascule vers l'interface 16", interface: 16))
    }

    @Test func aFailedBurstRestartsTheDegradedSpacingFromTheStart() async {
        let r = await degradedAt60s()
        r.interfaces.gone = []
        await r.monitor.carrierLost()
        var gaps: [Duration] = []
        for _ in 0..<5 {
            await r.monitor.step()
            gaps.append(r.monitor.nextDelay)
        }
        // Rafale (0, +2, +5 s), puis l'espacement dégradé reprend à son début.
        #expect(gaps == [.seconds(2), .seconds(3), .seconds(2), .seconds(4), .seconds(8)])
        #expect(r.monitor.health == .degraded)
    }

    @Test func aFlappingInterfaceDoesNotStormTheProbe() async {
        let r = await degradedAt60s()
        let probesBefore = r.echo.calls
        func flap(_ times: Int) async {
            for _ in 0..<times {
                r.interfaces.gone = [22]
                await r.monitor.carrierLost()
                r.interfaces.gone = []
                await r.monitor.carrierLost()
            }
        }
        func wakes() -> Int { r.events.filter { if case .interfaceBack = $0 { true } else { false } }.count }
        await flap(5)
        #expect(wakes() == 1)
        await steps(r.monitor, 3)                       // la rafale (toutes perdues)
        await flap(5)
        #expect(wakes() == 1)                           // pas de nouvelle rafale sans sonde ordinaire
        #expect(r.monitor.nextDelay == .seconds(2))
        await r.monitor.step()                          // sonde ordinaire
        await flap(1)
        #expect(wakes() == 2)
        #expect(r.echo.calls == probesBefore + 4)       // 3 sondes de rafale + 1 ordinaire, rien de plus
    }

    @Test func aWakeInterruptsTheLongSleep() async {
        let r = await degradedAt60s()
        let started = ContinuousClock.now
        async let slept: Void = r.monitor.sleepUntilNextStep(startedAt: started)   // 60 s
        try? await Task.sleep(for: .milliseconds(100))
        r.interfaces.gone = []
        await r.monitor.carrierLost()
        await slept
        #expect(ContinuousClock.now - started < .seconds(5))
    }

    /// Banc du 30/11 : un écho perdu dure 1,5 s ; l'intervalle se compte d'un départ à l'autre.
    @Test func intervalCountsFromProbeStart() {
        #expect(TunnelMonitor.remainingDelay(.seconds(2), elapsed: .milliseconds(1500)) == .milliseconds(500))
        #expect(TunnelMonitor.remainingDelay(.seconds(2), elapsed: .milliseconds(40)) == .milliseconds(1960))
        #expect(TunnelMonitor.remainingDelay(.seconds(2), elapsed: .seconds(5)) == .zero)   // après une réaction longue
    }

    @Test func pausedMonitorDoesNotProbeAndForgetsMisses() async {
        let r = rig(echo: [nil, nil])
        await steps(r.monitor, 2)
        #expect(r.monitor.health == .suspect(misses: 2))
        let value = await r.monitor.paused { () async -> Int in
            await r.monitor.step()
            return 7
        }
        #expect(value == 7)
        #expect(r.echo.calls == 2)              // aucun écho pendant la pause
        #expect(r.monitor.consecutiveMisses == 0)
        #expect(r.monitor.health == .healthy)
    }

    // MARK: - Interface porteuse disparue (essai de terrain du 02/12, T2 et T3)

    /// Terrain du 02/12 : Wi-Fi coupé, 3 s perdues dans une relance qui ne pouvait pas aboutir.
    @Test func goneCarrierSkipsRebindAndSwitches() async {
        let r = rig(echo: [nil, nil, nil], mode: .follow, current: 5, candidates: [16])
        r.interfaces.gone = [5]
        r.switcher.outcomes = [16: .committed]
        await steps(r.monitor, 3)
        #expect(r.rebinder.calls == 0)
        #expect(r.verifier.calls == 0)
        #expect(r.switcher.calls.map(\.0) == [16])
        #expect(r.monitor.health == .healthy)
        #expect(r.events.contains(.carrierLost(interface: 5)))
        #expect(!r.events.contains { if case .rebound = $0 { true } else { false } })
    }

    @Test func carrierLostReactsWithoutWaitingForEchoes() async {
        let r = rig(echo: [], mode: .follow, current: 5, candidates: [16])
        r.interfaces.gone = [5]
        r.switcher.outcomes = [16: .committed]
        await r.monitor.carrierLost()
        #expect(r.echo.calls == 0)               // aucun écho attendu
        #expect(r.rebinder.calls == 0)
        #expect(r.events == [.carrierLost(interface: 5), .switched(to: 16, outcome: .committed),
                             .recovered(by: "bascule vers l'interface 16", interface: 16)])
        #expect(r.monitor.health == .healthy)
    }

    @Test func carrierLostDoesNothingWhileCarrierIsUsable() async {
        let r = rig(echo: [], mode: .follow, current: 5, candidates: [16])
        await r.monitor.carrierLost()
        #expect(r.events.isEmpty)
        #expect(r.switcher.calls.isEmpty)
        #expect(r.monitor.health == .healthy)
    }

    @Test func carrierLostDoesNothingWhenTunnelIsNotPinned() async {
        let r = rig(echo: [], mode: .follow, current: 0, candidates: [16])
        r.interfaces.gone = [0]
        await r.monitor.carrierLost()
        #expect(r.events.isEmpty)
    }

    @Test func goneCarrierInManualModeDegradesWithoutRebind() async {
        let r = rig(echo: [], mode: .manual, current: 5, candidates: [16])
        r.interfaces.gone = [5]
        await r.monitor.carrierLost()
        #expect(r.rebinder.calls == 0)
        #expect(r.switcher.calls.isEmpty)
        #expect(r.monitor.health == .degraded)
        #expect(r.events.last == .degraded(reason: "interface porteuse disparue (mode manual : pas de bascule automatique)"))
    }

    @Test func carrierLostIsIgnoredOnceDegraded() async {
        let r = rig(echo: [], mode: .manual, current: 5, candidates: [16])
        r.interfaces.gone = [5]
        await r.monitor.carrierLost()
        let before = r.events.count
        await r.monitor.carrierLost()            // second signal (les changements d'interfaces arrivent en rafale)
        #expect(r.events.count == before)
    }

    @Test func carrierLostIsIgnoredWhilePaused() async {
        let r = rig(echo: [], mode: .follow, current: 5, candidates: [16])
        r.interfaces.gone = [5]
        await r.monitor.paused { await r.monitor.carrierLost() }
        #expect(r.events.isEmpty)
        #expect(r.switcher.calls.isEmpty)
    }

    // MARK: - Retour vers l'interface préférée (cadrage du 02/12, lot 2a)

    @MainActor
    final class FakeReturner: TunnelReturning {
        var target: UInt32?
        var asked = 0
        var outages = 0
        var attempts: [Bool] = []
        func returnTarget(carrier: UInt32, blocked: Set<UInt32>) async -> UInt32? {
            asked += 1
            return target
        }
        func outageHappened() { outages += 1 }
        func returnAttempted(to target: UInt32, committed: Bool) { attempts.append(committed) }
        func portalSeen(_ interface: UInt32, passed: Bool) {}
    }

    @Test func followModeReturnsToPreferredInterface() async {
        let r = rig(echo: [], mode: .follow, current: 16, candidates: [5])
        let returner = FakeReturner()
        returner.target = 5
        r.monitor.returner = returner
        r.switcher.outcomes = [5: .committed]
        await steps(r.monitor, 4)
        #expect(returner.asked == 0)             // la question n'est posée qu'un tour sur cinq
        await r.monitor.step()
        #expect(r.switcher.calls.map(\.0) == [5])
        #expect(r.switcher.calls.first?.1 == 16)
        #expect(returner.attempts == [true])
        #expect(r.events == [.returned(to: 5, outcome: .committed)])
        #expect(r.monitor.health == .healthy)
    }

    /// Retour express (12/12) : la question est posée tout de suite, pas au 5ᵉ tour sain.
    @Test func expressReturnAsksAtOnce() async {
        let r = rig(echo: [], mode: .follow, current: 16, candidates: [5])
        let returner = FakeReturner()
        returner.target = 5
        r.monitor.returner = returner
        r.switcher.outcomes = [5: .committed]
        let outcome = await r.monitor.considerReturnNow()
        #expect(outcome == .committed)
        #expect(r.switcher.calls.map(\.0) == [5])
        #expect(r.events == [.returned(to: 5, outcome: .committed)])
    }

    @Test func expressReturnFollowsTheSameRules() async {
        let manual = rig(echo: [], mode: .manual, current: 16, candidates: [5])
        let returner = FakeReturner()
        returner.target = 5
        manual.monitor.returner = returner
        #expect(await manual.monitor.considerReturnNow() == nil)
        let notReady = rig(echo: [], mode: .follow, current: 16, candidates: [5])
        notReady.monitor.returner = FakeReturner()          // aucune cible fiable
        #expect(await notReady.monitor.considerReturnNow() == nil)
        #expect(manual.switcher.calls.isEmpty && notReady.switcher.calls.isEmpty)
    }

    @Test func failedReturnIsReportedAndLeavesTheTunnelHealthy() async {
        let r = rig(echo: [], mode: .follow, current: 16, candidates: [5])
        let returner = FakeReturner()
        returner.target = 5
        r.monitor.returner = returner
        r.switcher.outcomes = [5: .rolledBack]
        await steps(r.monitor, 5)
        #expect(returner.attempts == [false])
        #expect(r.events == [.returned(to: 5, outcome: .rolledBack)])
        #expect(r.monitor.health == .healthy)
        #expect(r.rebinder.calls == 0)
    }

    @Test func noReturnOutsideFollowMode() async {
        for mode in [MonitorMode.manual, .locked] {
            let r = rig(echo: [], mode: mode, current: 16, candidates: [5])
            let returner = FakeReturner()
            returner.target = 5
            r.monitor.returner = returner
            await steps(r.monitor, 10)
            #expect(returner.asked == 0)
            #expect(r.switcher.calls.isEmpty)
        }
    }

    @Test func noReturnWhileTheTunnelIsSuspect() async {
        // Un écho perdu remet le compte des tours sains à zéro.
        let r = rig(echo: [20, 20, 20, 20, nil, 20, 20, 20, 20], mode: .follow, current: 16, candidates: [5])
        let returner = FakeReturner()
        returner.target = 5
        r.monitor.returner = returner
        await steps(r.monitor, 9)
        #expect(returner.asked == 0)
    }

    @Test func outageIsReportedToTheReturner() async {
        let r = rig(echo: [nil, nil, nil], verify: [.ok(ms: 90)])
        let returner = FakeReturner()
        r.monitor.returner = returner
        await steps(r.monitor, 3)
        #expect(returner.outages == 1)
    }

    // MARK: - Échos excusés (routes du tunnel changées à l'instant, CDC §7.4)

    @MainActor
    final class ScriptedExcuser: MissExcusing {
        var script: [String?]
        var calls = 0
        init(_ script: [String?]) { self.script = script }
        func excuseForMiss() async -> String? {
            defer { calls += 1 }
            return calls < script.count ? script[calls] : nil
        }
    }

    @Test func excusedMissIsNotCounted() async {
        let r = rig(echo: [nil, nil, nil, nil])
        r.monitor.excuser = ScriptedExcuser(["routes changées il y a 400 ms"])
        await r.monitor.step()
        #expect(r.monitor.consecutiveMisses == 0)
        #expect(r.monitor.health == .healthy)
        #expect(r.events == [.excused(reason: "routes changées il y a 400 ms")])
        // Les deux suivants comptent : toujours sous le seuil, aucune réaction.
        await steps(r.monitor, 2)
        #expect(r.monitor.health == .suspect(misses: 2))
        #expect(r.rebinder.calls == 0)
    }

    @Test func excuseDoesNotHideARealOutage() async {
        // Un écho excusé, puis trois perdus sans excuse : la panne est déclarée et la relance part.
        let r = rig(echo: [nil, nil, nil, nil], verify: [.ok(ms: 80)])
        r.monitor.excuser = ScriptedExcuser(["routes changées"])
        await steps(r.monitor, 4)
        #expect(r.events.contains(.down(misses: 3)))
        #expect(r.rebinder.calls == 1)
    }

    @Test func excuserIsNotAskedWhenEchoAnswers() async {
        let r = rig(echo: [20, 25])
        let excuser = ScriptedExcuser(["jamais demandé"])
        r.monitor.excuser = excuser
        await steps(r.monitor, 2)
        #expect(excuser.calls == 0)
        #expect(r.events.isEmpty)
    }
}
