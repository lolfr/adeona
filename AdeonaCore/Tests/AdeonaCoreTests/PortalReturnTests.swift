// SPDX-License-Identifier: AGPL-3.0-or-later
// Essai (tunnel sur l'iPhone) : un portail qui laisse sortir le ping mais
// pas le tunnel. Le retour ordinaire y est allé, a échoué, et l'anti-rebond a retenu le vrai retour.

import Foundation
import Testing
@testable import AdeonaCore

/// La vraie règle de retour, avec l'horloge du test : Wi-Fi (5) mieux classé que l'iPhone (20).
@MainActor
final class PolicyReturner: TunnelReturning {
    nonisolated static let wifi = InterfaceInfo(name: "en0", index: 5, displayName: "Wi-Fi", isUp: true, hasIPv4: true)
    nonisolated static let iphone = InterfaceInfo(name: "en3", index: 20, displayName: "iPhone USB", isUp: true, hasIPv4: true)
    var policy = ReturnPolicy()
    /// Tours sans perte du Wi-Fi : le ping sort, portail ou pas.
    var clean = 10
    let clock: FakeClock
    init(_ clock: FakeClock) { self.clock = clock }
    func returnTarget(carrier: UInt32, blocked: Set<UInt32>) async -> UInt32? {
        let clean = clean
        return policy.target(order: .standard, interfaces: [Self.wifi, Self.iphone], carrier: carrier, blocked: blocked,
                             cleanRounds: { $0 == 5 ? clean : 0 }, now: clock.date)
    }
    func outageHappened() { policy.noteOutage(now: clock.date) }
    func returnAttempted(to target: UInt32, committed: Bool) {
        policy.noteReturn(to: target, committed: committed, now: clock.date)
    }
    func portalSeen(_ interface: UInt32, passed: Bool) {
        if passed { policy.notePortalPassed(interface, now: clock.date) } else { policy.notePortalFound(interface, now: clock.date) }
    }
}

extension TunnelMonitorTests {
    /// Tunnel sain sur l'iPhone ; le Wi-Fi répond au ping mais une bascule vers lui échoue.
    private func busRig() -> (Rig, FakePortals, FakeClock, PolicyReturner) {
        let r = rig(echo: [], mode: .follow, current: 20, candidates: [5])
        let portals = FakePortals()
        let clock = FakeClock()
        let returner = PolicyReturner(clock)
        r.monitor.portalChecker = portals
        r.monitor.now = { clock.date }
        r.monitor.returner = returner
        r.switcher.outcomes = [5: .rolledBack]
        return (r, portals, clock, returner)
    }

    /// `seconds` de tours sains, un toutes les 2 s.
    private func run(_ r: Rig, _ clock: FakeClock, seconds: Int) async {
        for _ in 0..<(seconds / 2) {
            clock.advance(2)
            await r.monitor.step()
            await r.monitor.portalTask?.value
        }
    }

    /// La rafale du retour express : 3 mesures à 5 s, la question après chacune. Rend le délai.
    private func express(_ r: Rig, _ clock: FakeClock) async -> TimeInterval? {
        let started = clock.date
        clock.advance(1)
        for round in 0..<ExpressReturn.rounds {
            if round > 0 { clock.advance(ExpressReturn.spacing) }
            if await r.monitor.considerReturnNow() == .committed { return clock.date.timeIntervalSince(started) }
        }
        return nil
    }

    /// (a) puis (b) : aucune bascule en 4 minutes de portail, lente ni express ; portail passé, le
    /// retour express suffit, en 11 s.
    @Test func noReturnTowardsAnUnpassedPortal() async {
        let (r, portals, clock, returner) = busRig()
        let blocked = await r.monitor.suspectPortal(5)
        #expect(blocked)
        await run(r, clock, seconds: 240)
        let early = await express(r, clock)
        #expect(early == nil)
        #expect(r.switcher.calls.isEmpty)
        #expect(returner.policy.requiredRounds == 3)
        #expect(portals.checks.count > 40)

        portals.verdict = .open
        r.switcher.outcomes = [5: .committed]
        clock.advance(3)
        await r.monitor.checkPortals()
        #expect(r.events.last == .portal(interface: 5, passed: true))
        let delay = await express(r, clock)
        #expect(delay == 11)
        #expect(r.switcher.calls.map(\.0) == [5])
    }

    /// (b) Portail encore inconnu : un retour raté le fait tester, et ne durcit rien.
    @Test func aFailedReturnRevealsThePortalAndIsForgiven() async {
        let (r, portals, clock, returner) = busRig()
        await run(r, clock, seconds: 10)
        #expect(r.switcher.calls.count == 1)
        #expect(portals.checks == [5])
        #expect(r.monitor.portalBlocked == [5])
        #expect(returner.policy.requiredRounds == 3)
        await run(r, clock, seconds: 300)
        #expect(r.switcher.calls.count == 1)
        portals.verdict = .open
        r.switcher.outcomes = [5: .committed]
        clock.advance(3)
        await r.monitor.checkPortals()
        returner.clean = 3
        let delay = await express(r, clock)
        #expect(delay == 11)
    }

    /// (c) Retour raté sans portail : 6 tours exigés et 180 s d'attente, comme avant.
    @Test func aFailedReturnWithoutPortalStillWaits() async {
        let (r, portals, clock, returner) = busRig()
        portals.verdict = .open
        await run(r, clock, seconds: 180)
        #expect(r.switcher.calls.count == 1)
        #expect(returner.policy.requiredRounds == 6)
        await run(r, clock, seconds: 20)
        #expect(r.switcher.calls.count == 2)
    }

    /// Une bascule demandée à la main ne passe pas par le retour : la surveillance ne s'y oppose
    /// pas, elle est seulement en pause.
    @Test func aManualSwitchIsNotHeldByThePortal() async {
        let (r, _, _, _) = busRig()
        await r.monitor.suspectPortal(5)
        let outcome = await r.monitor.paused { await r.switcher.switchTo(target: 5, from: 20) }
        #expect(outcome == .rolledBack)
        #expect(r.switcher.calls.count == 1)
    }
}

struct PortalHistoryTests {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    /// (c) Le portail n'efface que le retour raté qu'il explique : ni les vraies coupures, ni un
    /// retour raté plus ancien, ni celui d'une autre interface.
    @Test func realDropsSurviveThePortal() {
        var policy = ReturnPolicy()
        policy.noteReturn(to: 5, committed: true, now: t0)
        policy.noteOutage(now: t0.addingTimeInterval(60))
        policy.noteReturn(to: 5, committed: false, now: t0.addingTimeInterval(400))
        #expect(policy.requiredRounds == 12)
        let forgiven = policy.notePortalFound(5, now: t0.addingTimeInterval(402))
        policy.notePortalPassed(5, now: t0.addingTimeInterval(460))
        #expect(forgiven)
        #expect(policy.requiredRounds == 6)

        policy.noteReturn(to: 5, committed: false, now: t0.addingTimeInterval(500))
        let other = policy.notePortalFound(22, now: t0.addingTimeInterval(501))
        let late = policy.notePortalFound(5, now: t0.addingTimeInterval(531))
        #expect(!other && !late)
        #expect(policy.requiredRounds == 12)
    }
}

struct PortalMenuTests {
    let wifi = PolicyReturner.wifi
    let iphone = PolicyReturner.iphone
    let ethernet = InterfaceInfo(name: "en8", index: 22, displayName: "USB LAN", isUp: true, hasIPv4: true)

    /// (d) Quand la ligne du portail s'affiche.
    @Test func thePortalLineIsForTheBestRankedOnly() {
        let order = FallbackOrder.standard
        #expect(order.waitingForPortal([wifi, iphone], carrier: 20, blocked: [5]) == wifi)
        #expect(order.waitingForPortal([wifi, iphone], carrier: 20, blocked: []) == nil)       // portail passé
        #expect(order.waitingForPortal([wifi, iphone], carrier: 5, blocked: [5]) == nil)       // déjà dessus
        #expect(order.waitingForPortal([wifi, iphone, ethernet], carrier: 20, blocked: [5]) == nil)
        #expect(order.waitingForPortal([wifi, iphone], carrier: 0, blocked: [5]) == nil)
    }

    @Test func bothLinesInFrench() {
        #expect(VerdictText.portalReturn(targetName: "Wi-Fi", carrierName: "USB iPhone").text
                == "◎ Wi-Fi : valide l'accès sur la page du portail · le tunnel reste sur USB iPhone")
        #expect(VerdictText.refusedReturn(targetName: "Wi-Fi", carrierName: "USB iPhone").text
                == "◎ Wi-Fi ne sort pas encore · le tunnel reste sur USB iPhone")
    }

    @Test(.enabled(if: Localization.bundle(for: "en") != nil, "catalogue non compilé par ce swift test"))
    func bothLinesInEnglish() {
        Localization.withLanguage("en") {
            #expect(VerdictText.portalReturn(targetName: "Wi-Fi", carrierName: "USB iPhone").text
                    == "◎ Wi-Fi: sign in on the portal page · the tunnel stays on USB iPhone")
            #expect(VerdictText.refusedReturn(targetName: "Wi-Fi", carrierName: "USB iPhone").text
                    == "◎ Wi-Fi can’t get out yet · the tunnel stays on USB iPhone")
        }
    }
}
