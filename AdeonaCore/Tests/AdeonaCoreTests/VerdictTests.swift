// SPDX-License-Identifier: AGPL-3.0-or-later
// Localisation de panne (F8) : un test par ligne de la table du cadrage §4 (CDC §9.3 : le verdict
// se teste sur des matrices synthétiques avant d'être branché sur des mesures réelles).

import Foundation
import Testing
@testable import AdeonaCore

private func mac(_ p: Reach, _ h: Reach, _ t: Reach, _ m: Reach) -> MacSight {
    MacSight(publicTarget: p, hubDirect: h, hubTunnel: t, home: m)
}

private func probes(_ tunnel: Reach, _ other: Reach, age: TimeInterval? = 20) -> ProbeSight {
    ProbeSight(vpsAge: age, vpsToHomeTunnel: tunnel, vpsToHomeOther: other)
}

// MARK: - La table, ligne par ligne

@Test func line1NothingGoesOutIsTheMac() {
    let verdict = Verdict.locate(mac: mac(.ko, .ko, .ko, .ko))
    #expect(verdict == Verdict(.mac, "Ce réseau ne sort pas (lien, portail d'accès)."))
    // Tunnel arrêté : même conclusion.
    #expect(Verdict.locate(mac: mac(.ko, .ko, .unknown, .unknown)).place == .mac)
}

@Test func line2HubSilentWhileInternetWorks() {
    #expect(Verdict.locate(mac: mac(.ok, .ko, .ko, .unknown)) == Verdict(.hub, "Le VPS ne répond pas ; Internet marche."))
    // Les sondes sont illisibles par construction (elles passent par le tunnel) : sans effet.
    #expect(Verdict.locate(mac: mac(.ok, .ko, .ko, .ko), probes: probes(.ko, .ko, age: 900)).place == .hub)
}

@Test func line3HubAnswersButNotThroughTheTunnel() {
    let verdict = Verdict.locate(mac: mac(.ok, .ok, .ko, .ko))
    #expect(verdict == Verdict(.tunnel, "Le hub répond mais pas par le tunnel (UDP filtré, clé, extension)."))
}

@Test func line4HomeAliveButItsTunnelIsDown() {
    let verdict = Verdict.locate(mac: mac(.ok, .ok, .ok, .ko), probes: probes(.ko, .ok))
    #expect(verdict == Verdict(.homeTunnel, "La maison est vivante ; son tunnel vers le hub est tombé."))
}

@Test func line5HomeUnreachableFromEverywhere() {
    let verdict = Verdict.locate(mac: mac(.ok, .ok, .ok, .ko), probes: probes(.ko, .ko))
    #expect(verdict == Verdict(.home, "La maison est injoignable de partout (connexion Internet, box ou serveur)."))
}

@Test func line6HomeAnswersButNotThisService() {
    let verdict = Verdict.locate(mac: mac(.ok, .ok, .ok, .ko), probes: probes(.ok, .ok))
    #expect(verdict == Verdict(.target, "La maison répond ; ce service-là, non."))
}

@Test func line7HubAnswersButNotInternet() {
    let verdict = Verdict.locate(mac: mac(.ko, .ok, .ok, .ok))
    #expect(verdict == Verdict(.mac, "Le hub répond mais pas Internet (DNS, route directe)."))
}

@Test func line8EverythingAnswers() {
    let verdict = Verdict.locate(mac: mac(.ok, .ok, .ok, .ok), probes: probes(.ok, .ok))
    #expect(verdict == Verdict(.none, "Tout répond.") && !verdict.isTrouble)
}

@Test func line9HomeSilentAndProbeMute() {
    let verdict = Verdict.locate(mac: mac(.ok, .ok, .ok, .ko), probes: probes(.ko, .ko, age: 260))
    #expect(verdict == Verdict(.undetermined, "La maison ne répond pas ; la sonde du VPS est muette depuis 4 min."))
    // Une publication vieille de 2 minutes pile est encore une mesure.
    #expect(Verdict.locate(mac: mac(.ok, .ok, .ok, .ko), probes: probes(.ko, .ko, age: 120)).place == .home)
}

// MARK: - Étage « Mac seul » et cas hors table

@Test func withoutProbesHomeTroubleStaysUndetermined() {
    let verdict = Verdict.locate(mac: mac(.ok, .ok, .ok, .ko))
    #expect(verdict == Verdict(.undetermined, "La maison ne répond pas : elle, ou son tunnel vers le hub. Sondes non lues."))
}

@Test func unknownMeasuresAccuseNobody() {
    // Tunnel arrêté à la main : ni T ni M ne sont mesurés.
    #expect(Verdict.locate(mac: mac(.ok, .ok, .unknown, .unknown)).place == .none)
    // Rien de mesuré du tout.
    #expect(Verdict.locate(mac: mac(.unknown, .unknown, .unknown, .unknown)).place == .none)
    // Maison pas encore mesurée.
    #expect(Verdict.locate(mac: mac(.ok, .ok, .ok, .unknown)).place == .none)
}

@Test func filteredDirectEchoDoesNotAccuseTheHub() {
    // Réseau qui filtre l'ICMP vers le hub, alors que le tunnel passe : le hub est joignable.
    #expect(Verdict.locate(mac: mac(.ok, .ko, .ok, .ok)).place == .none)
    #expect(Verdict.locate(mac: mac(.ko, .ko, .ok, .ok)).place == .mac, "le tunnel passe, pas Internet")
    #expect(Verdict.locate(mac: mac(.ok, .ko, .ok, .ko), probes: probes(.ko, .ko)).place == .home)
}

@Test func hubSilentWithoutPublicMeasureIsUndetermined() {
    let verdict = Verdict.locate(mac: mac(.unknown, .ko, .ko, .unknown))
    #expect(verdict.place == .undetermined)
}

@Test func partialProbeSightStaysHonest() {
    #expect(Verdict.locate(mac: mac(.ok, .ok, .ok, .ko), probes: probes(.ko, .unknown)).place == .undetermined)
    #expect(Verdict.locate(mac: mac(.ok, .ok, .ok, .ko), probes: probes(.unknown, .ok)).place == .undetermined)
    // Le tunnel de la maison répond au VPS : la maison est là, quel que soit l'autre chemin.
    #expect(Verdict.locate(mac: mac(.ok, .ok, .ok, .ko), probes: probes(.ok, .ko)).place == .target)
}

// MARK: - Quand annoncer

@Test func troubleNeedsTwoRoundsAndRecoveryIsImmediate() {
    var tracker = VerdictTracker()
    let ok = Verdict(.none, "Tout répond.")
    let hub = Verdict(.hub, "Le VPS ne répond pas ; Internet marche.")
    let tunnel = Verdict(.tunnel, "x")
    #expect(tracker.note(ok) == nil)
    #expect(tracker.note(hub) == nil, "un tour isolé n'annonce rien")
    #expect(tracker.note(ok) == nil, "et rien à démentir")
    #expect(tracker.note(hub) == nil)
    #expect(tracker.note(tunnel) == nil, "deux tours, mais pas au même endroit")
    #expect(tracker.note(tunnel) == tunnel)
    #expect(tracker.note(tunnel) == nil, "déjà annoncé")
    #expect(tracker.announced == tunnel)
    #expect(tracker.note(hub) == nil)
    #expect(tracker.note(hub) == hub, "la panne a changé d'endroit")
    #expect(tracker.note(ok) == ok, "le retour à la normale s'annonce tout de suite")
    #expect(tracker.note(ok) == nil)
}

@Test func sameplaceUpdatesItsSentenceSilently() {
    var tracker = VerdictTracker()
    let first = Verdict(.undetermined, "muette depuis 4 min")
    _ = tracker.note(first)
    #expect(tracker.note(first) == first)
    #expect(tracker.note(Verdict(.undetermined, "muette depuis 5 min")) == nil)
    #expect(tracker.announced.sentence == "muette depuis 5 min")
}

@Test func tcpProbeRefusesWhatDoesNotListen() {
    #expect(!DarwinTcpProbe.connects(host: "127.0.0.1", port: 1, timeout: .milliseconds(500)))
    #expect(!DarwinTcpProbe.connects(host: "pas une adresse", port: 80, timeout: .milliseconds(200)))
}

// MARK: - Seuils et textes

@Test func reachFollowsTheLossThreshold() {
    #expect(Reach.from(sent: 0, received: 0) == .unknown)
    #expect(Reach.from(sent: 4, received: 2) == .ok, "50 % de perte : pas encore ko")
    #expect(Reach.from(sent: 4, received: 1) == .ko)
    #expect(Reach.from(sent: 3, received: 3) == .ok && Reach.from(sent: 3, received: 0) == .ko)
}

@Test func verdictWordsAndDurations() {
    #expect(Verdict.Place.allCases.map(\.label) == ["rien", "Mac", "hub", "tunnel", "tunnel de la maison", "maison", "cible", "indéterminé"])
    #expect(Verdict.duration(45) == "45 s" && Verdict.duration(260) == "4 min" && Verdict.duration(3 * 3600 + 5) == "3 h")
}
