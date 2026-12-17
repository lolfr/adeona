// SPDX-License-Identifier: AGPL-3.0-or-later
// Historique des sites (F8 lot 5, lot 3) : lecture des résumés du service d'historique, effacement,
// glyphes C2, résumé vieilli C3.

import Foundation
import Testing
@testable import AdeonaCore

private let noon = ISO8601DateFormatter().date(from: "2026-12-09T12:00:00Z")!
private let topic = "probes/history/vps/home-tunnel/24h"

/// Un résumé tel que `resumes.py` le publie (JSON compact).
private func summary(ts: String = "2026-12-09T11:55:00Z", rounds: Int = 2760, answered: Int = 2714) -> Data {
    Data(#"{"ts":"\#(ts)","site":"vps","target":"home-tunnel","period":"24h","from":"2026-12-08T12:00:00Z","to":"2026-12-09T12:00:00Z","bucket_s":3600,"rounds":\#(rounds),"answered":\#(answered),"rtt_p50_ms":18.4,"rtt_p95_ms":24.0,"exact":false,"series":[["2026-12-09T10:00:00Z",120,118,18.0],["2026-12-09T11:00:00Z",0,0,null]]}"#.utf8)
}

@Test func aSummaryIsRead() throws {
    let history = try #require(ProbeHistory(topic: topic, payload: summary()))
    #expect(history.site == "vps")
    #expect(history.target == "home-tunnel")
    #expect(history.period == .day)
    #expect(history.bucketSeconds == 3600)
    #expect(history.rttP50Ms == 18.4)
    #expect(!history.exact)
    #expect(history.buckets.count == 2)
    #expect(history.buckets[0].answeredShare == 118.0 / 120.0)
}

@Test func anEmptyBucketIsAGapNotAZero() throws {
    let history = try #require(ProbeHistory(topic: topic, payload: summary()))
    #expect(history.buckets[1].answeredShare == nil)
    #expect(history.buckets[1].rttP50Ms == nil)
}

@Test func aGapCutsTheCurve() throws {
    let payload = Data(#"{"ts":"2026-12-09T11:55:00Z","from":"2026-12-09T11:00:00Z","to":"2026-12-09T12:00:00Z","bucket_s":300,"rounds":30,"answered":28,"exact":true,"series":[["2026-12-09T11:00:00Z",10,10,18.0],["2026-12-09T11:05:00Z",10,10,19.0],["2026-12-09T11:10:00Z",0,0,null],["2026-12-09T11:15:00Z",10,8,20.0]]}"#.utf8)
    let history = try #require(ProbeHistory(topic: "probes/history/vps/home-tunnel/1h", payload: payload))
    #expect(history.rttSegments.map(\.count) == [2, 1])
    #expect(history.exact)
}

@Test func topicsAreRecognisedStrictly() {
    #expect(ProbeHistory.key(topic: topic)?.period == .day)
    #expect(ProbeHistory.key(topic: "probes/history/home/public-dns/1h")?.period == .hour)
    #expect(ProbeHistory.key(topic: "probes/history/vps/home-tunnel/2h") == nil)
    #expect(ProbeHistory.key(topic: "probes/vps/measure/home-tunnel") == nil)
    #expect(ProbeHistory.key(topic: "probes/history/vps//24h") == nil)
}

@Test func theBoardKeepsSummariesApartFromMeasures() {
    var board = ProbeBoard()
    let kept = board.noteHistory(topic: topic, payload: summary())
    #expect(kept)
    // Un résumé n'est pas une mesure : il ne fait pas passer le canal à « connecté ».
    let asMeasure = board.note(topic: topic, payload: summary())
    #expect(!asMeasure)
    #expect(board.measures.isEmpty)
    #expect(board.histories(for: .day).map(\.id) == ["vps/home-tunnel"])
    #expect(board.histories(for: .week).isEmpty)
}

@Test func anEmptyMessageClearsTheSummary() {
    var board = ProbeBoard()
    board.noteHistory(topic: topic, payload: summary())
    let cleared = board.noteHistory(topic: topic, payload: Data())
    #expect(cleared)
    #expect(board.histories(for: .day).isEmpty)
    let clearedTwice = board.noteHistory(topic: topic, payload: Data())
    #expect(!clearedTwice)
}

@Test func anOlderSummaryDoesNotReplaceANewerOne() {
    var board = ProbeBoard()
    board.noteHistory(topic: topic, payload: summary(ts: "2026-12-09T11:55:00Z", answered: 2700))
    let replayed = board.noteHistory(topic: topic, payload: summary(ts: "2026-12-09T11:50:00Z", answered: 10))
    #expect(!replayed)
    #expect(board.histories(for: .day).first?.answered == 2700)
    board.reset()
    #expect(board.histories(for: .day).isEmpty)
}

@Test func glyphsFollowTheValidatedThresholds() {
    #expect(VerdictText.share(1.0) == LineText("◉ 100 %", .good))
    #expect(VerdictText.share(0.998) == LineText("◉ 99,8 %", .good))
    #expect(VerdictText.share(0.95) == LineText("◎ 95,0 %", .warning))
    #expect(VerdictText.share(0.41) == LineText("✕ 41,0 %", .bad))
    #expect(VerdictText.share(0.9).tone == .warning)
    #expect(VerdictText.share(0.899).tone == .bad)
}

@Test func aStaleSummarySaysWhenItWasMade() throws {
    let fresh = try #require(ProbeHistory(topic: topic, payload: summary(ts: "2026-12-09T11:50:00Z")))
    #expect(VerdictText.historyStamp(fresh, now: noon, timeZone: TimeZone(identifier: "Europe/Paris")!) == nil)
    let old = try #require(ProbeHistory(topic: topic, payload: summary(ts: "2026-12-09T11:40:00Z")))
    #expect(VerdictText.historyStamp(old, now: noon, timeZone: TimeZone(identifier: "Europe/Paris")!) == "résumé du 12:40")
}

@Test func periodsMatchTheServiceNames() {
    #expect(StatsPeriod.allCases.map(\.probeHistoryKey) == ["1h", "24h", "7d", "30d"])
    #expect(StatsPeriod(probeHistoryKey: "7d") == .week)
}
