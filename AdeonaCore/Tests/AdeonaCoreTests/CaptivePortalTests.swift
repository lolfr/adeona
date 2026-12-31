// SPDX-License-Identifier: AGPL-3.0-or-later
// Essai (Wi-Fi à portail captif, mode Voyage allumé) : portail testé par
// l'interface, retour express relancé une fois, délai annoncé aligné sur la rafale.

import Foundation
import Testing
@testable import AdeonaCore

@MainActor
final class FakePortals: PortalChecking {
    var verdict: PortalVerdict = .portal
    var checks: [UInt32] = []
    var wifi: Set<UInt32> = [5]
    func mayHavePortal(_ interface: UInt32) async -> Bool { wifi.contains(interface) }
    func check(_ interface: UInt32) async -> PortalVerdict {
        checks.append(interface)
        return verdict
    }
}

@MainActor
final class FakeClock {
    var date = Date(timeIntervalSince1970: 1_800_000_000)
    func advance(_ seconds: TimeInterval) { date = date.addingTimeInterval(seconds) }
}

extension TunnelMonitorTests {
    /// Voyage sur l'iPhone (20), le porteur disparaît ; seul reste un Wi-Fi (5) à portail.
    func portalRig() async -> (Rig, FakePortals, FakeClock) {
        let r = rig(echo: [], mode: .follow, current: 20, candidates: [5])
        r.echo.fallback = nil
        let portals = FakePortals()
        let clock = FakeClock()
        r.monitor.portalChecker = portals
        r.monitor.now = { clock.date }
        r.switcher.outcomes = [5: .refused]
        r.interfaces.gone = [20]
        await r.monitor.carrierLost()
        return (r, portals, clock)
    }

    /// (d) Un pré-vol refusé, un test de portail, puis plus aucun pré-vol tant qu'il n'est pas passé.
    @Test func aPortalStopsTheBurstOfPreflights() async {
        let (r, portals, clock) = await portalRig()
        #expect(r.monitor.health == .degraded)
        #expect(r.switcher.calls.map(\.0) == [5])
        #expect(portals.checks == [5])
        #expect(r.events.contains(.portal(interface: 5, passed: false)))
        #expect(r.monitor.portalBlocked == [5])
        #expect(r.monitor.nextDelay <= .seconds(3))
        // Une minute de tours dégradés (12 pré-vols) : aucun pré-vol, un test toutes les 3 s.
        for _ in 0..<20 {
            clock.advance(3)
            await r.monitor.step()
            await r.monitor.carrierLost()           // les interfaces bougent
        }
        #expect(r.switcher.calls.count == 1)
        #expect(portals.checks.count == 21)
        #expect(r.monitor.health == .degraded)
    }

    /// (d) Portail passé : la bascule part au test suivant, sans attendre la sonde espacée.
    @Test func thePassedPortalSwitchesAtOnce() async {
        let (r, portals, clock) = await portalRig()
        clock.advance(1)
        await r.monitor.step()
        #expect(portals.checks.count == 1)          // pas encore l'heure du test suivant
        portals.verdict = .open
        r.switcher.outcomes = [5: .committed]
        clock.advance(2)
        await r.monitor.step()
        #expect(r.switcher.calls.map(\.0) == [5, 5])
        #expect(r.events.contains(.portal(interface: 5, passed: true)))
        #expect(r.monitor.health == .healthy)
        #expect(r.monitor.portalBlocked.isEmpty)
        #expect(r.events.last == .recovered(by: "bascule vers l'interface 5", interface: 5))
    }

    /// Une interface qui ne peut pas avoir de portail (iPhone en USB) n'est pas testée.
    @Test func aRefusedIphoneIsNotTestedForAPortal() async {
        let r = rig(echo: [], mode: .follow, current: 5, candidates: [20])
        r.echo.fallback = nil
        let portals = FakePortals()
        r.monitor.portalChecker = portals
        r.switcher.outcomes = [20: .refused]
        r.interfaces.gone = [5]
        await r.monitor.carrierLost()
        #expect(portals.checks.isEmpty)
        #expect(r.monitor.portalBlocked.isEmpty)
    }

    /// Le tunnel est sain sur l'iPhone, le Wi-Fi a un portail : il est suivi à part, et son passage
    /// est annoncé (le retour express est à l'app).
    @Test func aPortalPassedWhileHealthyIsAnnounced() async {
        let r = rig(echo: [], mode: .follow, current: 20, candidates: [5])
        let portals = FakePortals()
        let clock = FakeClock()
        r.monitor.portalChecker = portals
        r.monitor.now = { clock.date }
        let blocked = await r.monitor.suspectPortal(5)
        #expect(blocked)
        portals.verdict = .open
        clock.advance(3)
        await r.monitor.checkPortals()
        #expect(r.events == [.portal(interface: 5, passed: false), .portal(interface: 5, passed: true)])
        #expect(r.switcher.calls.isEmpty)
        #expect(r.monitor.health == .healthy)
    }
}

struct CaptivePortalWatchTests {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func noAnswerDoesNotExclude() {
        var watch = CaptivePortalWatch()
        let suspected = watch.suspect(5)
        let outcome = watch.result(5, .noAnswer, now: t0)
        #expect(suspected)
        #expect(outcome == .clear)
        #expect(watch.excluded.isEmpty)
    }

    @Test func aBlockedPortalIsRetestedEveryThreeSeconds() {
        var watch = CaptivePortalWatch()
        let first = watch.suspect(5)
        let again = watch.suspect(5)
        #expect(first && !again)
        let blocked = watch.result(5, .portal, now: t0)
        #expect(blocked == .blocked)
        let early = watch.due(now: t0.addingTimeInterval(2.9))
        let due = watch.due(now: t0.addingTimeInterval(3))
        #expect(early.isEmpty && due == [5])
        let silent = watch.result(5, .noAnswer, now: t0.addingTimeInterval(3))
        #expect(silent == .none)
        #expect(watch.isBlocked(5))
        let dueAgain = watch.due(now: t0.addingTimeInterval(6))
        #expect(dueAgain == [5])
        let passed = watch.result(5, .open, now: t0.addingTimeInterval(6))
        #expect(passed == .passed)
        #expect(watch.excluded.isEmpty)
    }
}

struct ExpressSeriesTests {
    let wifi = InterfaceInfo(name: "en0", index: 5, displayName: "Wi-Fi", isUp: true, hasIPv4: true)
    let iphone = InterfaceInfo(name: "en3", index: 16, displayName: "iPhone USB", isUp: true, hasIPv4: true)
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    /// (a) Portail tout juste passé : la 1re mesure perd, la série repart une fois, et le retour se
    /// fait à la 3e mesure propre de la nouvelle série.
    @Test func oneLossRestartsTheSeriesThenReturns() {
        var series = ExpressSeries()
        var policy = ReturnPolicy()
        var rounds: [Bool] = []
        var returnedAt: Int?
        for (index, clean) in [false, true, true, true].enumerated() {
            rounds.append(clean)
            let step = series.measured(clean: clean)
            if index == 0 { #expect(step == .restart) }
            guard step == .ask else { continue }
            let trailing = rounds.reversed().prefix { $0 }.count
            if policy.target(order: .standard, interfaces: [wifi, iphone], carrier: 16,
                             cleanRounds: { $0 == 5 ? trailing : 0 }, now: t0) != nil {
                returnedAt = index + 1
                break
            }
        }
        #expect(returnedAt == 4)
    }

    @Test func aSecondLossGivesUp() {
        var series = ExpressSeries()
        let steps = [false, true, false].map { series.measured(clean: $0) }
        #expect(steps == [.restart, .ask, .giveUp])
    }

    /// Un décrochage peu après un retour compte (anti-rebond) : 6 tours exigés, et l'annonce
    /// tient compte de la rafale (3 tours à 5 s, puis 3 à 30 s), pas de 6 tours pleins.
    @Test func aRealDropStillHardens() {
        var policy = ReturnPolicy()
        policy.noteReturn(committed: true, now: t0)
        policy.noteOutage(now: t0.addingTimeInterval(60))
        #expect(policy.requiredRounds == 6)
        let expected = policy.expectedReturn(order: .standard, interfaces: [wifi, iphone], carrier: 16,
                                             cleanRounds: { _ in 0 }, expressRounds: ExpressReturn.rounds,
                                             now: t0.addingTimeInterval(120))
        #expect(expected?.seconds == 101)
        #expect(NoticeText.delay(101) == NoticeText.delay(90))
    }
}
