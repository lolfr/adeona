// SPDX-License-Identifier: AGPL-3.0-or-later
// Tests de la page Statistiques, lot 2 (croquis du 06/12) : frise, courbes, marques, table et
// lecture du dépôt. Aucune vue : des valeurs.

import Foundation
import Testing
@testable import AdeonaCore

/// 2026-12-06 10:00:00 UTC, un début d'heure.
private let t0 = Date(timeIntervalSince1970: 1_796_551_200)
private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }

private func point(_ series: String, _ seconds: TimeInterval, usable: Bool = true, carrier: Bool = false, rtt: Double? = 40) -> StatsPoint {
    StatsPoint(at: at(seconds), series: series, kind: series == "Wi-Fi" ? .wifi : .iphone, usable: usable, carrier: carrier, rttMs: rtt, rttHighMs: nil)
}

private func sample(_ service: String, _ seconds: TimeInterval, kind: InterfaceKind = .wifi, usable: Bool = true, carrier: Bool = false,
                    rtt: Double? = 40, score: Int? = 90) -> InterfaceSample {
    InterfaceSample(at: at(seconds), service: service, bsdName: "en0", kind: kind, usable: usable, carrier: carrier,
                    sent: usable ? 3 : 0, received: rtt == nil ? 0 : (usable ? 3 : 0), rttMinMs: rtt, rttMedianMs: rtt, rttMaxMs: rtt.map { $0 + 10 }, score: score)
}

// MARK: - Périodes

@Test func periodsHaveAStepAndASource() {
    #expect(StatsPeriod.allCases.map(\.label) == ["1 h", "24 h", "7 j", "30 j"])
    #expect(StatsPeriod.hour.step == 30 && StatsPeriod.day.step == 300 && StatsPeriod.month.step == 3600)
    #expect(!StatsPeriod.day.usesHourly && StatsPeriod.week.usesHourly)
}

// MARK: - Points

@Test func samplesAreBucketed() {
    let points = StatsPage.points(samples: [
        sample("Wi-Fi", 0, carrier: true, rtt: 20), sample("Wi-Fi", 30, carrier: true, rtt: 40), sample("Wi-Fi", 60, rtt: 60),
        sample("Wi-Fi", 300, usable: false, rtt: nil),
        sample("iPhone USB", 0, kind: .iphone, rtt: nil),
    ], step: 300)
    #expect(points.map { "\(Int($0.at.timeIntervalSince(t0))) \($0.series)" } == ["0 Wi-Fi", "0 iPhone USB", "300 Wi-Fi"])
    #expect(points[0].usable && points[0].carrier, "porteuse à 2 tours sur 3")
    #expect(points[0].rttMs == 40 && points[0].rttHighMs == 70)
    #expect(points[1].kind == .iphone && points[1].rttMs == nil)
    #expect(!points[2].usable)
}

@Test func hourlyPointsFollowTheMajority() {
    func hour(_ kind: InterfaceKind, rounds: Int, usable: Int, carrier: Int, p50: Double) -> InterfaceHour {
        InterfaceHour(hour: t0, service: "Dock", kind: kind, rounds: rounds, usableRounds: usable, carrierRounds: carrier,
                      sent: rounds * 3, received: rounds * 3, rttP50Ms: p50, rttP95Ms: p50 * 2, rttMaxMs: nil, scoreMedian: 90)
    }
    let points = StatsPage.points(hours: [hour(.ethernet, rounds: 20, usable: 20, carrier: 0, p50: 5),
                                          hour(.mobileRouter, rounds: 100, usable: 100, carrier: 70, p50: 50)])
    #expect(points.count == 1)
    #expect(points[0].kind == .mobileRouter && points[0].rttMs == 50 && points[0].rttHighMs == 100)
    #expect(points[0].usable && points[0].carrier, "70 tours porteurs sur 120")
}

// MARK: - Frise

@Test func spansMergeAndBreakOnGapsAndStateChanges() {
    let spans = StatsPage.spans([
        point("Wi-Fi", 0, carrier: true), point("Wi-Fi", 30, carrier: true),
        point("Wi-Fi", 60),                                  // même interface, ne porte plus
        point("Wi-Fi", 90, usable: false),                   // coupée : pas de trait
        point("Wi-Fi", 120), point("Wi-Fi", 150),
        point("Wi-Fi", 600),                                 // trou de mesure
        point("iPhone USB", 60, carrier: true),
    ], step: 30)
    #expect(spans == [
        StatsSpan(series: "Wi-Fi", start: at(0), end: at(60), carrier: true),
        StatsSpan(series: "Wi-Fi", start: at(60), end: at(90), carrier: false),
        StatsSpan(series: "Wi-Fi", start: at(120), end: at(180), carrier: false),
        StatsSpan(series: "Wi-Fi", start: at(600), end: at(630), carrier: false),
        StatsSpan(series: "iPhone USB", start: at(60), end: at(90), carrier: true),
    ])
    #expect(StatsPage.carrier(at: at(45), in: spans) == "Wi-Fi")
    #expect(StatsPage.carrier(at: at(75), in: spans) == "iPhone USB")
    #expect(StatsPage.carrier(at: at(300), in: spans) == nil)
}

@Test func routeSpansSkipUnknownRoutes() {
    let spans = StatsPage.routeSpans([
        TunnelPoint(at: at(0), rttMs: 40, rttHighMs: nil, route: .direct),
        TunnelPoint(at: at(30), rttMs: 40, rttHighMs: nil, route: .direct),
        TunnelPoint(at: at(60), rttMs: 40, rttHighMs: nil, route: .hub),
        TunnelPoint(at: at(90), rttMs: nil, rttHighMs: nil, route: nil),
        TunnelPoint(at: at(120), rttMs: 40, rttHighMs: nil, route: .hub),
    ], step: 30)
    #expect(spans == [RouteSpan(start: at(0), end: at(60), route: .direct), RouteSpan(start: at(60), end: at(150), route: .hub)])
}

@Test func marksComeFromStructuredEventsOnly() {
    let spans = [StatsSpan(series: "Wi-Fi", start: at(0), end: at(600), carrier: true),
                 StatsSpan(series: "iPhone USB", start: at(0), end: at(600), carrier: false)]
    func event(_ seconds: TimeInterval, _ detail: AppEvent.Detail?) -> AppEvent {
        AppEvent(date: at(seconds), kind: .switching, severity: .good, text: "texte libre", detail: detail)
    }
    let marks = StatsPage.marks(events: [
        event(60, .init(.switched, from: "Wi-Fi", to: "iPhone USB")),
        event(120, .init(.switchFailed, to: "Wi-Fi")),
        event(180, .init(.rebound)),
        event(240, nil),                                             // événement d'avant le 06/12
        event(300, .init(.switched, to: "Service inconnu")),
        event(360, .init(.routeHub)),
        event(9000, .init(.switched, to: "Wi-Fi")),                  // hors période
    ], from: at(0), to: at(600), spans: spans)
    #expect(marks.map { "\(Int($0.at.timeIntervalSince(t0))) \($0.series) \($0.symbol.rawValue)" } ==
            ["60 iPhone USB ▲", "120 Wi-Fi ✕", "180 Wi-Fi ○"])
}

@Test func oldEventsDecodeWithoutDetail() throws {
    let old = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","date":786000000,"kind":"switching","severity":"good","text":"Bascule Wi-Fi → iPhone USB"}"#
    let event = try JSONDecoder().decode(AppEvent.self, from: Data(old.utf8))
    #expect(event.detail == nil && event.nature == nil)
    // Une nature inconnue (version plus récente) reste lisible, sans marque.
    let newer = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","date":786000000,"kind":"switching","severity":"good","text":"x","detail":{"nature":"inconnue"}}"#
    let decoded = try JSONDecoder().decode(AppEvent.self, from: Data(newer.utf8))
    #expect(decoded.detail?.nature == "inconnue" && decoded.nature == nil)
    // Les fabriques posent le champ structuré.
    #expect(AppEvent.tunnelChanged(up: true, via: "Wi-Fi", at: t0).detail == AppEvent.Detail(.tunnelUp, to: "Wi-Fi"))
    #expect(AppEvent.routeChanged(splitOn: false, reason: nil, at: t0).nature == .routeDirect)
    #expect(AppEvent.monitored(.down(misses: 3), interfaceName: { _ in nil }, at: t0)?.nature == .outage)
    #expect(AppEvent.monitored(.switched(to: 5, outcome: .committed), interfaceName: { _ in "Wi-Fi" }, at: t0)?.detail == AppEvent.Detail(.switched, to: "Wi-Fi"))
    #expect(AppEvent.monitored(.returned(to: 5, outcome: .rolledBack), interfaceName: { _ in "Wi-Fi" }, at: t0)?.nature == .switchFailed)
}

// MARK: - Courbes

@Test func curvesBreakOnGapsAndMissingAnswers() {
    let curves = StatsPage.curves([
        point("Wi-Fi", 0, rtt: 40), point("Wi-Fi", 30, rtt: 42), point("Wi-Fi", 60, rtt: nil),
        point("Wi-Fi", 90, rtt: 44), point("Wi-Fi", 400, rtt: 46),
        point("iPhone USB", 0, rtt: 50),
    ], step: 30)
    #expect(curves.map(\.id) == ["Wi-Fi#0", "Wi-Fi#1", "Wi-Fi#2", "iPhone USB#0"])
    #expect(curves.map { $0.samples.map(\.rttMs) } == [[40, 42], [44], [46], [50]])
    #expect(StatsPage.tunnelCurves([TunnelPoint(at: at(0), rttMs: 44, rttHighMs: 60, route: .hub)], step: 30).first?.series == "par le tunnel")
}

// MARK: - Table

@Test func tableSharesUseMeasuredRounds() {
    func hour(_ service: String, _ kind: InterfaceKind, _ offset: TimeInterval, rounds: Int, usable: Int, carrier: Int,
              sent: Int, received: Int, p50: Double?, score: Int?) -> InterfaceHour {
        InterfaceHour(hour: at(offset), service: service, kind: kind, rounds: rounds, usableRounds: usable, carrierRounds: carrier,
                      sent: sent, received: received, rttP50Ms: p50, rttP95Ms: p50.map { $0 * 2 }, rttMaxMs: nil, scoreMedian: score)
    }
    let events = [
        AppEvent(date: t0, kind: .switching, severity: .good, text: "", detail: .init(.switched, to: "iPhone USB")),
        AppEvent(date: t0, kind: .switching, severity: .bad, text: "", detail: .init(.switchFailed, to: "iPhone USB")),
        AppEvent(date: t0, kind: .outage, severity: .bad, text: "", detail: .init(.outage)),
    ]
    let rows = StatsPage.table(hours: [
        hour("Wi-Fi", .wifi, 0, rounds: 120, usable: 120, carrier: 90, sent: 360, received: 354, p50: 40, score: 94),
        hour("Wi-Fi", .wifi, 3600, rounds: 120, usable: 60, carrier: 30, sent: 180, received: 180, p50: 44, score: 90),
        // L'iPhone n'a été branché que la première heure, 30 tours.
        hour("iPhone USB", .iphone, 0, rounds: 30, usable: 30, carrier: 30, sent: 90, received: 90, p50: 50, score: 88),
        // Vue sans adresse, jamais utilisable : pas de ligne dans la table.
        hour("Dock", .ethernet, 0, rounds: 40, usable: 0, carrier: 0, sent: 0, received: 0, p50: nil, score: nil),
    ], events: events)
    #expect(rows.map(\.series) == ["Wi-Fi", "iPhone USB"])
    let wifi = rows[0], phone = rows[1]
    #expect(wifi.available == 0.75 && wifi.carried == 0.5, "240 tours mesurés")
    #expect(wifi.scoreMedian == 92 && wifi.rttP50Ms == 42 && wifi.rttP95Ms == 84)
    #expect(abs((wifi.lossPct ?? 0) - 1.111) < 0.001)
    #expect(phone.available == 0.125 && phone.carried == 0.125, "30 tours sur 240, pas sur 30")
    #expect(phone.switchesOK == 1 && phone.switchesFailed == 1 && wifi.switchesOK == 0)
    #expect(StatsPage.table(hours: [], events: events).isEmpty)

    let summary = StatsPage.tunnelSummary(hours: [
        TunnelHour(hour: t0, rounds: 120, sent: 1800, received: 1791, rttP50Ms: 44, rttP95Ms: 90, rttMaxMs: 400, hubRounds: 120, directRounds: 0),
    ], events: events)
    #expect(summary == TunnelSummary(answeredPct: 99.5, rttMedianMs: 44, outages: 1))
    #expect(StatsPage.tunnelSentence(summary) == "Tunnel : 99,5 % des échos revenus · médiane 44 ms · 1 panne")
    #expect(StatsPage.tunnelSentence(TunnelSummary(answeredPct: nil, rttMedianMs: nil, outages: 0)) == "Tunnel : aucune mesure sur la période.")
}

@Test func tableTexts() {
    #expect(StatsPage.percent(0.96) == "96 %" && StatsPage.percent(0.004) == "< 1 %" && StatsPage.percent(0) == "0 %")
    #expect(StatsPage.loss(0.2) == "0,2 %" && StatsPage.loss(nil) == "—")
    #expect(StatsPage.milliseconds(41.4) == "41" && StatsPage.milliseconds(nil) == "—")
    #expect(StatsPage.switches(ok: 12, failed: 1) == "12 ok · 1 ratée")
    #expect(StatsPage.switches(ok: 0, failed: 2) == "2 ratées" && StatsPage.switches(ok: 0, failed: 0) == "—")
}

// MARK: - Lecture du dépôt

@Test func snapshotReadsRawThenHourlyWithoutLag() throws {
    let store = try StatsStore(path: ":memory:")
    #expect(try store.snapshot(period: .day, now: at(0), events: []).isEmpty)

    // Deux heures de Wi-Fi porteur ; l'iPhone branché la deuxième heure.
    var samples: [InterfaceSample] = []
    for tick in 0..<240 {
        let seconds = TimeInterval(tick * 30)
        samples.append(sample("Wi-Fi", seconds, carrier: true))
        if tick >= 120 { samples.append(sample("iPhone USB", seconds, kind: .iphone, rtt: 50)) }
    }
    try store.insert(samples)
    for tick in 0..<240 {
        try store.insert(TunnelSample(at: at(TimeInterval(tick * 30)), carrierService: "Wi-Fi", sent: 15, received: 15,
                                      rttMedianMs: 44, rttMaxMs: 60, route: tick < 120 ? .direct : .hub))
    }
    let now = at(7200)
    let switched = AppEvent(date: at(3700), kind: .switching, severity: .good, text: "", detail: .init(.switched, to: "iPhone USB"))

    // 1 h : dans les échantillons, au tour près.
    let hour = try store.snapshot(period: .hour, now: now, events: [switched])
    #expect(hour.firstMeasure == t0 && hour.lastMeasure == at(7170))
    // Première mesure en cours d'heure : c'est elle qu'on annonce, même après l'agrégation.
    let late = try StatsStore(path: ":memory:")
    try late.insert([sample("Wi-Fi", 3180), sample("Wi-Fi", 3900)])
    try late.maintain(now: at(7300))
    #expect(try late.measureBounds().first == at(3180))
    #expect(hour.spans == [StatsSpan(series: "Wi-Fi", start: at(3600), end: now, carrier: true),
                           StatsSpan(series: "iPhone USB", start: at(3600), end: now, carrier: false)])
    #expect(hour.routeSpans == [RouteSpan(start: at(3600), end: now, route: .hub)])
    #expect(hour.marks.map(\.series) == ["iPhone USB"])
    #expect(hour.curves.map(\.id) == ["Wi-Fi#0", "iPhone USB#0"] && hour.curves[0].samples.count == 120)
    #expect(hour.tunnelCurves.first?.samples.count == 120)
    #expect(hour.kinds == ["Wi-Fi": .wifi, "iPhone USB": .iphone])
    #expect(!hour.isPartial)

    // 7 j, AVANT tout entretien : les heures sont calculées à la volée, la page ne retarde pas.
    let week = try store.snapshot(period: .week, now: now, events: [switched])
    #expect(week.isPartial, "les mesures ne remontent pas à 7 jours")
    #expect(week.spans.first == StatsSpan(series: "Wi-Fi", start: t0, end: now, carrier: true))
    #expect(week.table.map(\.series) == ["Wi-Fi", "iPhone USB"])
    #expect(week.table[0].available == 1 && week.table[0].carried == 1)
    #expect(week.table[1].available == 0.5 && week.table[1].switchesOK == 1)
    #expect(week.tunnel.answeredPct == 100 && week.tunnel.rttMedianMs == 44)

    // Après l'entretien, mêmes chiffres : rien n'est compté deux fois.
    try store.maintain(now: now)
    let after = try store.snapshot(period: .week, now: now, events: [switched])
    #expect(after.table == week.table && after.spans == week.spans && after.tunnel == week.tunnel)
}

// MARK: - Échelle du RTT (défaut D6 du 08/12)

@Test func aLonePeakDoesNotSetTheScale() {
    // La capture du 08/12 : une heure entre 17 et 50 ms, un point à 950 ms.
    let calm = (0..<60).map { 17 + Double($0 % 34) }
    let ceiling = StatsPage.rttCeiling(calm + [950])
    #expect(ceiling != nil)
    #expect((ceiling ?? 0) < 100)
    #expect((ceiling ?? 0) >= 50, "tout le reste doit tenir sous le plafond")
}

@Test func aCalmSeriesKeepsItsOrdinaryScale() {
    #expect(StatsPage.rttCeiling((0..<60).map { 17 + Double($0 % 34) }) == nil)
    // Une série haute et régulière n'est pas un pic.
    #expect(StatsPage.rttCeiling((0..<60).map { 400 + Double($0) }) == nil)
}

@Test func tooFewValuesNeverCapTheScale() {
    #expect(StatsPage.rttCeiling([20, 22, 950]) == nil)
    #expect(StatsPage.rttCeiling([]) == nil)
}
