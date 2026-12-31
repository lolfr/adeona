// SPDX-License-Identifier: AGPL-3.0-or-later
// Mode Voyage au montage du tunnel : pas d'allumage avant la première décision « maison ou
// pas ». Heure simulée, détecteur réel.

import Foundation
import Testing
@testable import AdeonaCore

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }
private let homeNet = "198.51.100.0/24"
private let atHome = HomeCandidate(ifName: "en0", ifIndex: 14, ipv4: "198.51.100.20")
private let elsewhere = HomeCandidate(ifName: "en0", ifIndex: 14, ipv4: "203.0.113.9")

/// Allumage, et attente arrondie à la milliseconde.
private func turnedOn(_ action: VoyageStartGate.Action) -> (ms: Int, timedOut: Bool)? {
    guard case .turnOn(let ms, let timedOut) = action else { return nil }
    return (Int(ms.rounded()), timedOut)
}

/// Joue le détecteur et le portillon ensemble, comme l'extension : la première décision du
/// détecteur ouvre le portillon. Rend l'action du portillon.
private func firstDecision(_ detector: HomeDetector, _ gate: inout VoyageStartGate, now: Date) -> VoyageStartGate.Action {
    detector.decided ? gate.decided(home: !detector.splitOn, now: now) : .none
}

@Test func atHomeTheModeIsNeverTurnedOn() {
    var gate = VoyageStartGate()
    var detector = HomeDetector(subnet: homeNet)
    #expect(gate.request(now: at(0)) == .wait)
    #expect(detector.observe([atHome], now: at(0.1)) == [.prove(atHome)])
    #expect(!detector.decided)                               // preuve en cours : rien n'est décidé
    _ = detector.proofResult(true, for: atHome, detail: "ok", now: at(0.2))
    var actions: [VoyageStartGate.Action] = []
    for second in 1...7 {
        _ = detector.tick(now: at(Double(second)))
        actions.append(firstDecision(detector, &gate, now: at(Double(second))))
        actions.append(gate.tick(now: at(Double(second))))
    }
    // Preuve à 0,2 s, puis 5 s stables : maison décidée au tic de 6 s.
    #expect(actions.contains { if case .suspended(let ms) = $0 { Int(ms.rounded()) == 6000 } else { false } })
    #expect(!actions.contains { if case .turnOn = $0 { true } else { false } })
    #expect(gate.tick(now: at(30)) == .none)                 // délai maximum dépassé : rien
    #expect(gate.verdict == .home)
}

@Test func awayTheModeTurnsOnAtTheVerdictWithoutWaiting() {
    // Réseau de la maison absent : décidé au premier événement de chemin.
    var gate = VoyageStartGate()
    var detector = HomeDetector(subnet: homeNet)
    #expect(gate.request(now: at(0)) == .wait)
    _ = detector.observe([elsewhere], now: at(0.05))
    let away = turnedOn(firstDecision(detector, &gate, now: at(0.05)))
    #expect(away?.ms == 50 && away?.timedOut == false)

    // Même plage d'adresses ailleurs (hôtel) : décidé quand la preuve échoue, sans délai maximum.
    var hotelGate = VoyageStartGate()
    var hotel = HomeDetector(subnet: homeNet)
    #expect(hotelGate.request(now: at(0)) == .wait)
    _ = hotel.observe([atHome], now: at(0.1))
    #expect(!hotel.decided)
    _ = hotel.proofResult(false, for: atHome, detail: "délai de 2 s dépassé", inconclusive: true, now: at(2.1))
    let atHotel = turnedOn(firstDecision(hotel, &hotelGate, now: at(2.1)))
    #expect(atHotel?.ms == 2100 && atHotel?.timedOut == false)
}

@Test func withoutAnyVerdictTheModeTurnsOnAtTheMaximumDelay() {
    var gate = VoyageStartGate()
    #expect(gate.request(now: at(0)) == .wait)
    #expect(gate.tick(now: at(5)) == .none)
    let late = turnedOn(gate.tick(now: at(VoyageStartGate.maxWait)))
    #expect(late?.ms == Int(VoyageStartGate.maxWait * 1000) && late?.timedOut == true)
    #expect(gate.request(now: at(20)) == .now)               // plus d'attente pour cette montée
    #expect(gate.decided(home: false, now: at(21)) == .none) // décision tardive : ignorée
}

@Test func aDecisionTakenBeforeTheRequestDoesNotDelayIt() {
    // App relancée (P7) : l'extension a décidé depuis longtemps, l'allumage est immédiat.
    var gate = VoyageStartGate()
    #expect(gate.decided(home: false, now: at(0)) == .none)
    #expect(gate.request(now: at(600)) == .now)
}

@Test func aWithdrawnRequestIsNotTurnedOnLater() {
    var gate = VoyageStartGate()
    #expect(gate.request(now: at(0)) == .wait)
    gate.cancel()
    #expect(!gate.isWaiting)
    #expect(gate.decided(home: false, now: at(1)) == .none)
    #expect(gate.tick(now: at(30)) == .none)
}
