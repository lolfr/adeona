// SPDX-License-Identifier: AGPL-3.0-or-later
// Décision : porteuse disparue et aucune connexion ailleurs, ce n'est pas une panne
// du tunnel. macOS ne distingue pas un Wi-Fi coupé à la main d'un réseau perdu (la radio reste
// allumée) : seule compte la connexion disponible.

import Foundation
import Testing
@testable import AdeonaCore

extension TunnelMonitorTests {
    /// Tunnel sur le Wi-Fi (5) ; la porteuse disparaît. `candidates` : les autres interfaces.
    func lossRig(candidates: [UInt32] = []) async -> (Rig, FakeClock) {
        let r = rig(echo: [], mode: .follow, current: 5, candidates: candidates)
        r.echo.fallback = nil
        let clock = FakeClock()
        r.monitor.now = { clock.date }
        r.interfaces.gone = [5]
        await r.monitor.carrierLost()
        return (r, clock)
    }

    func degradedCount(_ r: Rig) -> Int { r.events.filter { if case .degraded = $0 { true } else { false } }.count }
    func waitingCount(_ r: Rig) -> Int { r.events.filter { if case .waiting = $0 { true } else { false } }.count }

    /// (a) Aucune autre interface : en attente, aucun « dégradé » (donc aucune alerte) pendant
    /// 10 min, rétabli au retour de l'interface par la sonde immédiate.
    @Test func noNetworkAnywhereWaitsQuietly() async {
        let (r, clock) = await lossRig()
        #expect(r.events.last == .waiting(reason: "aucune connexion disponible"))
        #expect(degradedCount(r) == 0)
        #expect(r.monitor.waitingForNetwork)
        #expect(r.monitor.health == .degraded)          // la sonde continue comme en panne
        for _ in 0..<20 {
            clock.advance(30)
            await r.monitor.step()
        }
        #expect(degradedCount(r) == 0)
        #expect(waitingCount(r) == 1)
        r.interfaces.gone = []
        r.echo.fallback = 25
        await r.monitor.carrierLost()
        #expect(r.events.last == .interfaceBack(interface: 5, appeared: false))
        await r.monitor.step()
        #expect(r.monitor.health == .healthy)
        #expect(!r.monitor.waitingForNetwork)
    }

    /// (b) iPhone présent, le tunnel n'y passe pas : dégradé et alerte, comme avant.
    @Test func anIphoneThatDoesNotCarryIsAnOutage() async {
        let (r, _) = await lossRig(candidates: [20])   // bascule refusée (défaut du faux : annulée)
        #expect(r.switcher.calls.map(\.0) == [20])
        #expect(degradedCount(r) == 1)
        #expect(waitingCount(r) == 0)
        #expect(!r.monitor.waitingForNetwork)
    }

    /// (c) iPhone présent et qui passe : bascule comme avant.
    @Test func anIphoneThatCarriesTakesOver() async {
        let r = rig(echo: [], mode: .follow, current: 5, candidates: [20])
        r.echo.fallback = nil
        r.switcher.outcomes = [20: .committed]
        r.interfaces.gone = [5]
        await r.monitor.carrierLost()
        #expect(r.events == [.carrierLost(interface: 5), .switched(to: 20, outcome: .committed),
                             .recovered(by: "bascule vers l'interface 20", interface: 20)])
        #expect(r.monitor.health == .healthy)
    }

    /// (d) En attente, une interface avec réseau apparaît mais le tunnel n'y passe pas : encore en
    /// attente tant que le délai court (iPhone pas encore prêt), dégradé et alerte au-delà.
    @Test func aNetworkThatDoesNotCarryEndsTheWaitAfterTheGrace() async {
        let (r, clock) = await lossRig()
        r.interfaces.candidates = [20]                  // iPhone branché, la bascule est refusée
        await r.monitor.carrierLost()
        #expect(r.switcher.calls.map(\.0) == [20])
        #expect(r.monitor.waitingForNetwork)
        for _ in 0..<4 {                                // 15 s
            await r.monitor.step()
            clock.advance(5)
        }
        #expect(r.monitor.waitingForNetwork)
        #expect(degradedCount(r) == 0)
        await r.monitor.step()                          // 20 s
        #expect(!r.monitor.waitingForNetwork)
        #expect(r.events.last == .degraded(reason: "connexion disponible, tunnel non rétabli en 20 s"))
        #expect(degradedCount(r) == 1)
    }

    /// Dégradé faute de passer par l'iPhone, puis l'iPhone est débranché : plus aucune connexion,
    /// en attente (l'alerte est retirée par l'app).
    @Test func losingTheLastNetworkTurnsDegradedIntoWaiting() async {
        let (r, _) = await lossRig(candidates: [20])
        #expect(degradedCount(r) == 1)
        r.interfaces.candidates = []
        await r.monitor.step()
        #expect(r.events.last == .waiting(reason: "aucune connexion disponible"))
        #expect(r.monitor.waitingForNetwork)
    }

    /// (e) Portail : prioritaire. Un Wi-Fi à portail est une connexion — pas d'attente — et un
    /// portail constaté pendant l'attente y met fin tout de suite.
    @Test func aPortalIsNotWaiting() async {
        let (r, portals, _) = await portalRig()
        #expect(portals.checks == [5])
        #expect(waitingCount(r) == 0)
        #expect(degradedCount(r) == 1)
    }

    @Test func aPortalFoundWhileWaitingEndsTheWait() async {
        let (r, _) = await lossRig()
        let portals = FakePortals()
        portals.wifi = [7]
        r.monitor.portalChecker = portals
        r.interfaces.candidates = [7]                   // un Wi-Fi à portail apparaît
        r.switcher.outcomes = [7: .refused]
        await r.monitor.carrierLost()
        #expect(r.events.contains(.portal(interface: 7, passed: false)))
        await r.monitor.step()
        #expect(!r.monitor.waitingForNetwork)
        #expect(r.events.last == .degraded(reason: "portail à passer"))
    }
}
