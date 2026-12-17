// SPDX-License-Identifier: AGPL-3.0-or-later
// Lecture des mesures des sondes (F8 lot 3) : messages réels des sondes, fraîcheur, étage 2.

import Foundation
import Testing
@testable import AdeonaCore

private let noon = ISO8601DateFormatter().date(from: "2026-12-08T12:00:00Z")!

private func payload(_ json: String) -> Data { Data(json.utf8) }

@Test func aPingMeasureIsRead() throws {
    let measure = try #require(ProbeMeasure(
        topic: "probes/vps/measure/home-tunnel",
        payload: payload(#"{"ts":"2026-12-08T11:59:40Z","target":"home-tunnel","rtt_ms":[18.2,17.1,19.0],"loss":0.0}"#)))
    #expect(measure.site == "vps")
    #expect(measure.target == "home-tunnel")
    #expect(measure.reach == .ok)
    #expect(measure.rttMs == 17.1)
    #expect(noon.timeIntervalSince(measure.date) == 20)
}

@Test func aLostPingIsKo() throws {
    let measure = try #require(ProbeMeasure(
        topic: "probes/vps/measure/home-tunnel",
        payload: payload(#"{"ts":"2026-12-08T11:59:40Z","target":"home-tunnel","rtt_ms":[],"loss":1.0}"#)))
    #expect(measure.reach == .ko)
    #expect(measure.rttMs == nil)
}

@Test func moreThanHalfLostIsKoEvenWithOneReply() throws {
    let measure = try #require(ProbeMeasure(
        topic: "probes/vps/measure/x",
        payload: payload(#"{"ts":"2026-12-08T11:59:40Z","rtt_ms":[40],"loss":0.67}"#)))
    #expect(measure.reach == .ko)
}

@Test func aTargetAnswersIfOneOfItsMeasuresAnswers() throws {
    // home-tailscale : écho perdu, mais le port TCP répond.
    let measure = try #require(ProbeMeasure(
        topic: "probes/vps/measure/home-tailscale",
        payload: payload(#"{"ts":"2026-12-08T11:59:40Z","rtt_ms":[],"loss":1.0,"tcp_ms":31.5}"#)))
    #expect(measure.reach == .ok)
}

@Test func aRefusedTcpConnectionIsKo() throws {
    let measure = try #require(ProbeMeasure(
        topic: "probes/vps/measure/home-broker-tunnel",
        payload: payload(#"{"ts":"2026-12-08T11:59:40Z","tcp_ms":null,"tcp_error":"timeout"}"#)))
    #expect(measure.reach == .ko)
}

@Test func otherTopicsAndUnreadableMessagesAreNotMeasures() {
    #expect(ProbeMeasure(topic: "probes/vps/health", payload: payload(#"{"ts":"2026-12-08T11:59:40Z"}"#)) == nil)
    #expect(ProbeMeasure(topic: "probes/vps/wg/mac", payload: payload(#"{"ts":"2026-12-08T11:59:40Z"}"#)) == nil)
    #expect(ProbeMeasure(topic: "probes/vps/measure/x", payload: payload("pas du json")) == nil)
    #expect(ProbeMeasure(topic: "probes/vps/measure/x", payload: payload(#"{"loss":0}"#)) == nil)
    #expect(ProbeMeasure(topic: "autre/probe/vps/measure/x", payload: payload(#"{"ts":"2026-12-08T11:59:40Z"}"#)) == nil)
}

@Test func aBoardThatReadNothingIsUnread() {
    #expect(ProbeBoard().sight(now: noon) == .unread)
}

@Test func freshMeasuresFeedTheSecondStage() {
    var board = ProbeBoard()
    board.note(topic: "probes/vps/measure/home-tunnel",
               payload: payload(#"{"ts":"2026-12-08T11:59:40Z","rtt_ms":[],"loss":1.0}"#))
    board.note(topic: "probes/vps/measure/home-tailscale",
               payload: payload(#"{"ts":"2026-12-08T11:59:45Z","rtt_ms":[30],"loss":0.0}"#))
    let sight = board.sight(now: noon)
    #expect(sight == ProbeSight(vpsAge: 15, vpsToHomeTunnel: .ko, vpsToHomeOther: .ok))
    // La maison ne répond pas au Mac, son tunnel est tombé mais elle vit : ligne 4 de la table.
    let verdict = Verdict.locate(mac: MacSight(publicTarget: .ok, hubDirect: .ok, hubTunnel: .ok, home: .ko), probes: sight)
    #expect(verdict.place == .homeTunnel)
}

@Test func aRetainedMessageFromADeadProbeIsNotAMeasure() {
    var board = ProbeBoard()
    board.note(topic: "probes/vps/measure/home-tunnel",
               payload: payload(#"{"ts":"2026-12-08T09:00:00Z","rtt_ms":[18],"loss":0.0}"#))
    let sight = board.sight(now: noon)
    #expect(sight.vpsAge == TimeInterval(3 * 3600))
    #expect(sight.vpsToHomeTunnel == .unknown)
    #expect(!sight.isFresh)
}

@Test func theOtherSiteDoesNotRefreshTheVps() {
    var board = ProbeBoard()
    board.note(topic: "probes/home/measure/vps-tunnel",
               payload: payload(#"{"ts":"2026-12-08T11:59:50Z","rtt_ms":[18],"loss":0.0}"#))
    #expect(board.sight(now: noon) == .unread)
    #expect(board.age(site: "home", now: noon) == 10)
}

@Test func anOlderReplayDoesNotReplaceANewerMeasure() {
    var board = ProbeBoard()
    let topic = "probes/vps/measure/home-tunnel"
    let kept = board.note(topic: topic, payload: payload(#"{"ts":"2026-12-08T11:59:50Z","rtt_ms":[18],"loss":0.0}"#))
    let replayed = board.note(topic: topic, payload: payload(#"{"ts":"2026-12-08T11:59:20Z","rtt_ms":[],"loss":1.0}"#))
    #expect(kept)
    #expect(!replayed)
    #expect(board.reach(site: "vps", target: "home-tunnel", now: noon) == .ok)
    board.reset()
    #expect(board.sight(now: noon) == .unread)
}

// MARK: - Préfixe des sujets (`[Probes] Topics` du profil de site)

@Test func aMultiLevelTopicPrefixIsRead() {
    var board = ProbeBoard(topics: "home/net/probes")
    #expect(board.topicFilter == "home/net/probes/#")
    let measure = Data(#"{"ts":"2026-12-08T11:59:40Z","rtt_ms":[18],"loss":0.0}"#.utf8)
    let kept = board.note(topic: "home/net/probes/vps/measure/home-tunnel", payload: measure)
    #expect(kept && board.measures["vps/home-tunnel"]?.target == "home-tunnel")
    // Le préfixe par défaut n'est pas celui de ce site : ignoré, jamais pris pour un autre.
    let other = board.note(topic: "probes/vps/measure/home-tunnel", payload: measure)
    let longer = board.note(topic: "home/net/probesX/vps/measure/home-tunnel", payload: measure)
    #expect(!other && !longer)
    #expect(ProbeHistory.key(topic: "home/net/probes/history/vps/home-tunnel/24h", prefix: "home/net/probes")?.period == .day)
    #expect(ProbeHistory.key(topic: "home/net/probes/history/vps/home-tunnel/24h") == nil)
}
