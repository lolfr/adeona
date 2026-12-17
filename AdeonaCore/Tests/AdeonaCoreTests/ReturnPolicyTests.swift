// SPDX-License-Identifier: AGPL-3.0-or-later
// Retour automatique vers l'interface préférée : règle pure, heure fournie.

import Foundation
import Testing
@testable import AdeonaCore

struct ReturnPolicyTests {
    let wifi = InterfaceInfo(name: "en0", index: 5, displayName: "Wi-Fi", isUp: true, hasIPv4: true)
    let iphone = InterfaceInfo(name: "en3", index: 16, displayName: "iPhone USB", isUp: true, hasIPv4: true)
    let ethernet = InterfaceInfo(name: "en8", index: 22, displayName: "USB 10/100/1000 LAN", isUp: true, hasIPv4: true)
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    func ask(_ policy: inout ReturnPolicy, _ interfaces: [InterfaceInfo], carrier: UInt32, clean: [UInt32: Int], at seconds: TimeInterval = 0) -> UInt32? {
        policy.target(order: .standard, interfaces: interfaces, carrier: carrier, cleanRounds: { clean[$0] ?? 0 }, now: t0.addingTimeInterval(seconds))
    }

    /// Terrain du 02/12 : tunnel replié sur l'iPhone, Wi-Fi revenu.
    @Test func returnsToWifiOnceItIsReliable() {
        var policy = ReturnPolicy()
        #expect(ask(&policy, [wifi, iphone], carrier: 16, clean: [5: 2]) == nil)
        #expect(ask(&policy, [wifi, iphone], carrier: 16, clean: [5: 3]) == 5)
    }

    /// Notifications (12/12, T3) : délai annoncé = tours propres qui manquent × 30 s.
    @Test func expectedReturnCountsTheMissingCleanRounds() {
        var policy = ReturnPolicy()
        let now = t0
        let soon = policy.expectedReturn(order: .standard, interfaces: [wifi, iphone], carrier: 16, cleanRounds: { $0 == 5 ? 1 : 0 }, now: now)
        #expect(soon?.target == 5)
        #expect(soon?.seconds == 60)
        let ready = policy.expectedReturn(order: .standard, interfaces: [wifi, iphone], carrier: 16, cleanRounds: { _ in 7 }, now: now)
        #expect(ready?.seconds == 0)
        #expect(policy.expectedReturn(order: .standard, interfaces: [iphone], carrier: 16, cleanRounds: { _ in 0 }, now: now) == nil)
        #expect(policy.expectedReturn(order: .standard, interfaces: [wifi, iphone], carrier: 5, cleanRounds: { _ in 0 }, now: now) == nil)
        policy.noteManualChoice()
        #expect(policy.expectedReturn(order: .standard, interfaces: [wifi, iphone], carrier: 16, cleanRounds: { _ in 0 }, now: now) == nil)
    }

    /// Essai du 12/12 : 2 tours propres sur 3, le suivant dans 9 s → retour attendu dans 9 s, pas 30.
    @Test func expectedReturnStartsFromTheNextRound() {
        var policy = ReturnPolicy()
        let soon = policy.expectedReturn(order: .standard, interfaces: [wifi, iphone], carrier: 16,
                                         cleanRounds: { $0 == 5 ? 2 : 0 }, nextRoundIn: 9, now: t0)
        #expect(soon?.seconds == 9)
        let two = policy.expectedReturn(order: .standard, interfaces: [wifi, iphone], carrier: 16,
                                        cleanRounds: { _ in 0 }, nextRoundIn: 12, now: t0)
        #expect(two?.seconds == 72)
    }

    @Test func expectedReturnWaitsOutAFailedReturn() {
        var policy = ReturnPolicy()
        policy.noteReturn(committed: false, now: t0)   // exigence 6 tours, pas d'essai avant 180 s
        let wait = policy.expectedReturn(order: .standard, interfaces: [wifi, iphone], carrier: 16, cleanRounds: { _ in 6 }, now: t0.addingTimeInterval(30))
        #expect(wait?.seconds == 150)
    }

    @Test func neverLeavesForALowerRankedInterface() {
        var policy = ReturnPolicy()
        #expect(ask(&policy, [wifi, iphone], carrier: 5, clean: [16: 20]) == nil)
    }

    @Test func picksTheBestRankedAmongReliableOnes() {
        var policy = ReturnPolicy()
        #expect(ask(&policy, [wifi, iphone, ethernet], carrier: 16, clean: [5: 5, 22: 5]) == 22)
        #expect(ask(&policy, [wifi, iphone, ethernet], carrier: 16, clean: [5: 5, 22: 1]) == 5)
    }

    @Test func unusableOrUnknownInterfacesAreIgnored() {
        var policy = ReturnPolicy()
        let wifiDown = InterfaceInfo(name: "en0", index: 5, displayName: "Wi-Fi", isUp: true, hasIPv4: false)
        #expect(ask(&policy, [wifiDown, iphone], carrier: 16, clean: [5: 9]) == nil)
        #expect(ask(&policy, [wifi], carrier: 16, clean: [5: 9]) == nil)   // porteur inconnu
        #expect(ask(&policy, [wifi, iphone], carrier: 0, clean: [5: 9]) == nil)
    }

    @Test func outageSoonAfterAReturnDoublesTheRequirement() {
        var policy = ReturnPolicy()
        policy.noteReturn(committed: true, now: t0)
        policy.noteOutage(now: t0.addingTimeInterval(120))
        #expect(policy.requiredRounds == 6)
        #expect(ask(&policy, [wifi, iphone], carrier: 16, clean: [5: 5], at: 300) == nil)
        #expect(ask(&policy, [wifi, iphone], carrier: 16, clean: [5: 6], at: 300) == 5)
    }

    @Test func outageLongAfterAReturnChangesNothing() {
        var policy = ReturnPolicy()
        policy.noteReturn(committed: true, now: t0)
        policy.noteOutage(now: t0.addingTimeInterval(301))
        #expect(policy.requiredRounds == 3)
    }

    @Test func requirementIsCappedAndRelaxesAfterCalm() {
        var policy = ReturnPolicy()
        for step in 0..<6 {
            let at = t0.addingTimeInterval(Double(step) * 100)
            policy.noteReturn(committed: true, now: at)
            policy.noteOutage(now: at.addingTimeInterval(10))
        }
        #expect(policy.requiredRounds == 18)
        // Dernière panne à t0 + 510 s : 30 minutes plus tard, retour à l'exigence de base.
        #expect(ask(&policy, [wifi, iphone], carrier: 16, clean: [5: 3], at: 510 + 1799) == nil)
        #expect(ask(&policy, [wifi, iphone], carrier: 16, clean: [5: 3], at: 510 + 1800) == 5)
        #expect(policy.requiredRounds == 3)
    }

    @Test func failedReturnWaitsBeforeTheNextAttempt() {
        var policy = ReturnPolicy()
        policy.noteReturn(committed: false, now: t0)
        #expect(policy.requiredRounds == 6)
        // Pas de nouvel essai avant 6 tours (180 s), même si les mesures sont bonnes.
        #expect(ask(&policy, [wifi, iphone], carrier: 16, clean: [5: 20], at: 179) == nil)
        #expect(ask(&policy, [wifi, iphone], carrier: 16, clean: [5: 20], at: 180) == 5)
    }

    @Test func manualChoiceSuspendsUntilOutageOrModeChange() {
        var policy = ReturnPolicy()
        policy.noteManualChoice()
        #expect(ask(&policy, [wifi, iphone], carrier: 16, clean: [5: 9]) == nil)
        policy.noteOutage(now: t0)
        #expect(ask(&policy, [wifi, iphone], carrier: 16, clean: [5: 9]) == 5)
        policy.noteManualChoice()
        policy.noteModeChange()
        #expect(ask(&policy, [wifi, iphone], carrier: 16, clean: [5: 9]) == 5)
    }
}
