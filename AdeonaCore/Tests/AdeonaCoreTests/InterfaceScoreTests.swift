// SPDX-License-Identifier: AGPL-3.0-or-later
// Tests du score des interfaces (CDC F1, cadrage du 01/12) : formule, fenêtre, garde-fou, affichage.

import CoreGraphics
import Foundation
import Testing
@testable import AdeonaCore

private let t0 = Date(timeIntervalSince1970: 1_796_100_000)
private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }
private func round(_ seconds: TimeInterval, _ rtts: [Double], sent: Int = 3) -> ProbeRound {
    ProbeRound(at: at(seconds), sent: sent, rttMs: rtts)
}

// MARK: - Formule

@Test func scoreFollowsV1ThresholdsWithoutThroughput() {
    #expect(InterfaceScore.score(medianRttMs: 20, lossPct: 0) == 100)
    #expect(InterfaceScore.score(medianRttMs: 30, lossPct: 0) == 100, "30 ms : note de latence maximale")
    #expect(InterfaceScore.score(medianRttMs: 140, lossPct: 0) == 71, "mi-chemin en latence : 4/7 × 0,5 + 3/7")
    #expect(InterfaceScore.score(medianRttMs: 250, lossPct: 0) == 43, "latence nulle, perte parfaite : 3/7")
    #expect(InterfaceScore.score(medianRttMs: 20, lossPct: 10) == 79, "10 % de perte : 4/7 + 3/7 × 0,5")
    #expect(InterfaceScore.score(medianRttMs: 20, lossPct: 20) == 57)
    #expect(InterfaceScore.score(medianRttMs: 20, lossPct: 60) == 57, "au-delà de 20 %, la note de perte reste nulle")
    #expect(InterfaceScore.score(medianRttMs: nil, lossPct: 100) == 0, "aucun écho revenu")
}

@Test func medianAndPercentile() {
    #expect(InterfaceScore.median([]) == nil)
    #expect(InterfaceScore.median([42]) == 42)
    #expect(InterfaceScore.median([94, 20, 25]) == 25)
    #expect(InterfaceScore.median([10, 20, 30, 40]) == 25)
    #expect(InterfaceScore.percentile([10, 20, 30, 40, 50], 0.9) == 46)
    // Le cas mesuré le 01/12 : la moyenne (58) trompe, la médiane non.
    #expect(InterfaceScore.median([19.6, 22, 24, 80, 94.4]) == 24)
}

// MARK: - Fenêtre

@Test func noScoreBeforeThreeRoundsButRttIsShown() {
    var board = Scoreboard()
    #expect(board.metrics(for: 5) == nil)
    board.record(round(0, [20, 22, 21]), for: 5)
    board.record(round(30, [23, 20, 22]), for: 5)
    let warming = board.metrics(for: 5)
    #expect(warming?.score == nil, "deux tours : trop peu pour une médiane")
    #expect(warming?.rttMs == 21.5)
    #expect(warming?.rounds == 2)
    board.record(round(60, [21, 22, 20]), for: 5)
    #expect(board.metrics(for: 5)?.score == 100)
}

@Test func lossJitterAndHistoryOverTheWindow() {
    var board = Scoreboard()
    board.record(round(0, [20, 30]), for: 16)          // un écho perdu sur trois
    board.record(round(30, []), for: 16)               // tour sans réponse
    board.record(round(60, [40, 50, 100]), for: 16)
    let metrics = board.metrics(for: 16)!
    #expect(metrics.lossPct! > 44.4 && metrics.lossPct! < 44.5, "4 échos perdus sur 9")
    #expect(metrics.rttMs == 40)
    #expect(metrics.jitterMs == 40, "90ᵉ centile (80) moins médiane (40)")
    #expect(metrics.history == [25, nil, 50])
    #expect(metrics.score == 55, "latence 40 ms et plus de 20 % de perte : 100 × 4/7 × (1 − 10/220) = 54,5")
}

@Test func deadInterfaceScoresZero() {
    var board = Scoreboard()
    for step in 0..<3 { board.record(round(Double(step) * 30, []), for: 22) }
    let metrics = board.metrics(for: 22)!
    #expect(metrics.score == 0)
    #expect(metrics.rttMs == nil)
    #expect(metrics.lossPct == 100)
}

@Test func pruneForgetsOldRoundsAndGoneInterfaces() {
    var board = Scoreboard()
    board.record(round(0, [200, 210, 220]), for: 5)
    board.record(round(590, [20, 21, 22]), for: 5)
    board.record(round(600, [20, 21, 22]), for: 5)
    board.record(round(610, [20, 21, 22]), for: 5)
    board.record(round(600, [30, 30, 30]), for: 16)
    board.prune(now: at(610), keeping: [5])
    #expect(board.interfaces == [5], "l'iPhone débranché est oublié")
    #expect(board.metrics(for: 5)?.rounds == 3, "le tour vieux de plus de 10 min est sorti de la fenêtre")
    #expect(board.metrics(for: 5)?.rttMs == 21)
}

// MARK: - Garde-fou « ICMP filtré » sur l'interface porteuse (T6)

@Test func filteredPingDoesNotZeroTheCarrier() {
    var board = Scoreboard()
    for step in 0..<3 { board.record(round(Double(step) * 30, []), for: 5) }
    #expect(board.metrics(for: 5)?.score == 0)
    // Le tunnel répond par cette interface en 40 ms : le score ne descend pas sous celui de ce RTT.
    let floored = board.metrics(for: 5, tunnelRttMs: 40)!
    #expect(floored.score == 97)
    #expect(floored.flooredByTunnel)
    #expect(floored.rttMs == nil, "la mesure, elle, n'est pas maquillée")
}

@Test func floorNeverLowersAGoodScore() {
    var board = Scoreboard()
    for step in 0..<3 { board.record(round(Double(step) * 30, [20, 21, 22]), for: 5) }
    let metrics = board.metrics(for: 5, tunnelRttMs: 200)!
    #expect(metrics.score == 100)
    #expect(!metrics.flooredByTunnel)
}

// MARK: - Affichage

@Test func glyphsFollowTheScore() {
    #expect(InterfaceScore.glyph(score: 94, usable: true) == "◉")
    #expect(InterfaceScore.glyph(score: 90, usable: true) == "◉")
    #expect(InterfaceScore.glyph(score: 89, usable: true) == "◎")
    #expect(InterfaceScore.glyph(score: 50, usable: true) == "◎")
    #expect(InterfaceScore.glyph(score: 49, usable: true) == "○")
    #expect(InterfaceScore.glyph(score: 0, usable: true) == "✕")
    #expect(InterfaceScore.glyph(score: nil, usable: true) == "◎", "pas encore mesurée")
    #expect(InterfaceScore.glyph(score: 94, usable: false) == "○")
}

@Test func scoreColumnTexts() {
    let good = InterfaceMetrics(score: 94, rttMs: 4.4, lossPct: 0, jitterMs: 1, rounds: 20, history: [])
    #expect(MenuText.scoreAndRtt(good) == "94 · 4 ms")
    #expect(MenuText.loss(good) == "0 %")
    #expect(MenuText.scoreAndRtt(nil) == "—")
    #expect(MenuText.loss(nil) == "—")
    #expect(MenuText.scoreAndRtt(InterfaceMetrics(score: nil, rttMs: 23, lossPct: 0, jitterMs: 0, rounds: 1, history: [])) == "… · 23 ms")
    #expect(MenuText.scoreAndRtt(InterfaceMetrics(score: 0, rttMs: nil, lossPct: 100, jitterMs: nil, rounds: 3, history: [])) == "0 · sans réponse")
    #expect(MenuText.loss(InterfaceMetrics(score: 54, rttMs: 40, lossPct: 44.44, jitterMs: 40, rounds: 3, history: [])) == "44,4 %")
}

@Test func scoresReachRowsAndIcon() {
    let wifi = InterfaceInfo(name: "en0", index: 5, displayName: "Wi-Fi", isUp: true, hasIPv4: true)
    let ethernet = InterfaceInfo(name: "en3", index: 22, displayName: "Ethernet", isUp: true, hasIPv4: true, kind: .ethernet)
    let phone = InterfaceInfo(name: "en7", index: 16, displayName: "iPhone USB", isUp: false, hasIPv4: false)
    let metrics: [UInt32: InterfaceMetrics] = [
        5: InterfaceMetrics(score: 94, rttMs: 21, lossPct: 0, jitterMs: 2, rounds: 20, history: []),
        22: InterfaceMetrics(score: 0, rttMs: nil, lossPct: 100, jitterMs: nil, rounds: 3, history: []),
        16: InterfaceMetrics(score: 80, rttMs: 60, lossPct: 0, jitterMs: 5, rounds: 20, history: []),
    ]
    let state = UIState.derive(UIInputs(interfaces: [wifi, ethernet, phone], tunnel: .up, carrierIndex: 5, health: .healthy, metrics: metrics))
    #expect(state.rows.map(\.score) == [0, 94, nil], "une interface inutilisable n'a pas de mesure courante")
    #expect(state.icon.slots.map(\.score) == [0, 94, nil])
    #expect(MenuText.accessibility(state.rows[1]) == "Wi-Fi, score 94, 21 millisecondes, porte le tunnel")

    // Barres : la hauteur suit le score (0 → 3 pt, 94 → 11 pt).
    let bars = BarsIcon.shapes(for: state.icon)
    #expect(bars[0] == .filledRect(CGRect(x: 4.5, y: 9, width: 4, height: 3), radius: 1, opacity: 0.4))
    #expect(bars[1] == .filledRect(CGRect(x: 10, y: 1, width: 4, height: 11), radius: 1, opacity: 1))
    // Glyphes : ✕ pour un score de 0, ◉ à 94.
    #expect(GlyphsIcon.glyph(for: state.icon.slots[0]) == .failed)
    #expect(GlyphsIcon.glyph(for: state.icon.slots[1]) == .strong)
}
