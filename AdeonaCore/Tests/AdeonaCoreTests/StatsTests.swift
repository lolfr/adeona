// SPDX-License-Identifier: AGPL-3.0-or-later
// Tests des statistiques, lot 1 (cadrage du 06/12) : échantillons, agrégats horaires, dépôt SQLite
// en mémoire, rétention, élagage des événements.

import Foundation
import Testing
@testable import AdeonaCore

/// 2026-12-06 10:00:00 UTC, un début d'heure.
private let t0 = Date(timeIntervalSince1970: 1_796_551_200)
private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }

private let wifi = InterfaceInfo(name: "en0", index: 5, displayName: "Wi-Fi", isUp: true, hasIPv4: true)
private let dock = InterfaceInfo(name: "en2", index: 22, displayName: "DockCaseAxUSBToLAN", isUp: true, hasIPv4: true, kind: .mobileRouter)

private func sample(_ info: InterfaceInfo, _ seconds: TimeInterval, rtts: [Double], sent: Int = 3, carrier: Bool = false, score: Int? = 90) -> InterfaceSample {
    InterfaceSample(info: info, round: ProbeRound(at: at(seconds), sent: sent, rttMs: rtts), carrier: carrier, score: score, at: at(seconds))
}

// MARK: - Échantillons

@Test func t0IsAnHourStart() {
    #expect(StatsRollup.hourStart(t0) == t0)
    #expect(StatsRollup.hourStart(at(3599)) == t0)
    #expect(StatsRollup.hourStart(at(3600)) == at(3600))
}

@Test func interfaceSampleSummarisesARound() {
    let s = sample(wifi, 30, rtts: [40, 20, 30], carrier: true)
    #expect(s.service == "Wi-Fi" && s.bsdName == "en0" && s.kind == .wifi)
    #expect(s.usable && s.carrier)
    #expect(s.sent == 3 && s.received == 3)
    #expect(s.rttMinMs == 20 && s.rttMedianMs == 30 && s.rttMaxMs == 40)

    // Interface présente mais non sondée : une ligne quand même, pour la disponibilité.
    let down = InterfaceInfo(name: "en3", index: 16, displayName: "iPhone USB", isUp: false, hasIPv4: false)
    let idle = InterfaceSample(info: down, round: nil, carrier: false, score: nil, at: at(30))
    #expect(!idle.usable && idle.sent == 0 && idle.received == 0)
    #expect(idle.rttMedianMs == nil && idle.score == nil)
}

@Test func tunnelWindowSummarisesThenRestarts() {
    var window = TunnelWindow()
    #expect(window.flush(at: at(30), carrierService: "Wi-Fi", route: .hub) == nil, "aucun écho : pas de ligne")
    for rtt in [44.0, nil, 50, 46] as [Double?] { window.note(rtt) }
    let s = window.flush(at: at(30), carrierService: "Wi-Fi", route: .hub)
    #expect(s == TunnelSample(at: at(30), carrierService: "Wi-Fi", sent: 4, received: 3, rttMedianMs: 46, rttMaxMs: 50, route: .hub))
    #expect(window.flush(at: at(60), carrierService: "Wi-Fi", route: .hub) == nil, "la fenêtre est repartie de zéro")

    // Tout perdu : une ligne, sans RTT.
    window.note(nil)
    let lost = window.flush(at: at(60), carrierService: nil, route: nil)
    #expect(lost?.sent == 1 && lost?.received == 0 && lost?.rttMedianMs == nil)
}

// MARK: - Agrégats

@Test func interfaceHoursGroupByHourServiceAndKind() {
    let ethernetDock = InterfaceInfo(name: "en2", index: 22, displayName: "DockCaseAxUSBToLAN", isUp: true, hasIPv4: true, kind: .ethernet)
    let hours = StatsRollup.interfaceHours([
        sample(wifi, 0, rtts: [20, 20, 20], carrier: true, score: 100),
        sample(wifi, 30, rtts: [40, 40], carrier: true, score: 80),          // un écho perdu
        sample(wifi, 60, rtts: [], carrier: false, score: nil),              // tout perdu
        sample(wifi, 3600, rtts: [30, 30, 30]),                              // heure suivante
        sample(dock, 0, rtts: [50, 50, 50]),
        sample(ethernetDock, 30, rtts: [5, 5, 5]),                           // même dock, autre famille
    ])
    #expect(hours.map { "\(Int($0.hour.timeIntervalSince(t0))) \($0.service) \($0.kind.rawValue)" } == [
        "0 DockCaseAxUSBToLAN ethernet", "0 DockCaseAxUSBToLAN mobileRouter", "0 Wi-Fi wifi", "3600 Wi-Fi wifi",
    ])
    let first = hours[2]
    #expect(first.rounds == 3 && first.usableRounds == 3 && first.carrierRounds == 2)
    #expect(first.sent == 9 && first.received == 5)
    #expect(abs((first.lossPct ?? 0) - 44.44) < 0.01)
    #expect(first.rttP50Ms == 30, "médiane des médianes de tour, le tour sans réponse n'en a pas")
    #expect(first.rttMaxMs == 40)
    #expect(first.scoreMedian == 90)
}

@Test func tunnelHoursCountRoutes() {
    let hours = StatsRollup.tunnelHours([
        TunnelSample(at: at(0), carrierService: "Wi-Fi", sent: 15, received: 15, rttMedianMs: 40, rttMaxMs: 60, route: .hub),
        TunnelSample(at: at(30), carrierService: "Wi-Fi", sent: 15, received: 12, rttMedianMs: 50, rttMaxMs: 400, route: .direct),
        TunnelSample(at: at(60), carrierService: nil, sent: 15, received: 0, rttMedianMs: nil, rttMaxMs: nil, route: nil),
    ])
    #expect(hours.count == 1)
    #expect(hours[0].rounds == 3 && hours[0].sent == 45 && hours[0].received == 27)
    #expect(hours[0].hubRounds == 1 && hours[0].directRounds == 1)
    #expect(hours[0].rttP50Ms == 45 && hours[0].rttMaxMs == 400)
    #expect(abs((hours[0].lossPct ?? 0) - 40) < 0.001)
}

// MARK: - Dépôt

@Test func storeRoundTripsSamples() throws {
    let store = try StatsStore(path: ":memory:")
    let rows = [sample(wifi, 30, rtts: [40, 20, 30], carrier: true), sample(dock, 30, rtts: [], score: nil)]
    try store.insert(rows)
    let tunnel = TunnelSample(at: at(30), carrierService: "Wi-Fi", sent: 15, received: 14, rttMedianMs: 44.5, rttMaxMs: 90, route: .hub)
    try store.insert(tunnel)
    try store.insert(TunnelSample(at: at(60), carrierService: nil, sent: 15, received: 0, rttMedianMs: nil, rttMaxMs: nil, route: nil))

    #expect(try store.interfaceSamples(from: t0, to: at(3600)) == [rows[1], rows[0]], "triés par heure puis service")
    #expect(try store.tunnelSamples(from: t0, to: at(60)) == [tunnel], "borne haute exclue")
    #expect(try store.tunnelSamples(from: t0, to: at(3600)).last?.route == nil)
    #expect(try store.interfaceSamples(from: at(3600), to: at(7200)).isEmpty)
}

@Test func maintainAggregatesFullHoursOnly() throws {
    let store = try StatsStore(path: ":memory:")
    try store.insert([sample(wifi, 0, rtts: [20, 20, 20]), sample(wifi, 30, rtts: [40, 40, 40]),
                      sample(wifi, 3600, rtts: [30, 30, 30])])
    try store.insert(TunnelSample(at: at(0), carrierService: "Wi-Fi", sent: 15, received: 15, rttMedianMs: 40, rttMaxMs: 60, route: .hub))

    // À 10:59, l'heure de 10:00 n'est pas finie : rien.
    #expect(try store.maintain(now: at(3540)) == StatsStore.Maintenance(hoursWritten: 0, rowsPurged: 0))
    // À 11:05, l'heure de 10:00 est pleine ; celle de 11:00 non.
    #expect(try store.maintain(now: at(3900)).hoursWritten == 2)
    let hours = try store.interfaceHours(from: t0, to: at(86400))
    #expect(hours.count == 1 && hours[0].hour == t0 && hours[0].rounds == 2 && hours[0].rttP50Ms == 30)
    #expect(try store.tunnelHours(from: t0, to: at(86400)).first?.hubRounds == 1)

    // Répéter ne double rien ; l'heure suivante s'ajoute quand elle est pleine.
    try store.maintain(now: at(3960))
    #expect(try store.interfaceHours(from: t0, to: at(86400)).count == 1)
    try store.maintain(now: at(7300))
    #expect(try store.interfaceHours(from: t0, to: at(86400)).map(\.rounds) == [2, 1])
}

@Test func maintainPurgesAfterAggregating() throws {
    let store = try StatsStore(path: ":memory:")
    try store.insert([sample(wifi, 0, rtts: [20, 20, 20])])
    try store.insert(TunnelSample(at: at(0), carrierService: "Wi-Fi", sent: 15, received: 15, rttMedianMs: 40, rttMaxMs: 60, route: .hub))

    // 49 h plus tard, jamais entretenu : l'échantillon est agrégé AVANT d'être retiré.
    let later = at(49 * 3600)
    let done = try store.maintain(now: later)
    #expect(done == StatsStore.Maintenance(hoursWritten: 2, rowsPurged: 2))
    #expect(try store.interfaceSamples(from: t0, to: later).isEmpty)
    #expect(try store.interfaceHours(from: t0, to: later).count == 1)

    // 91 jours plus tard, l'agrégat part à son tour.
    #expect(try store.maintain(now: at(91 * 86400)).rowsPurged == 2)
    #expect(try store.interfaceHours(from: t0, to: at(92 * 86400)).isEmpty)
    #expect(try store.tunnelHours(from: t0, to: at(92 * 86400)).isEmpty)
}

@Test func storeReopensItsFileAndRefusesANewerSchema() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("adeona-stats-\(UUID().uuidString).sqlite")
    defer {
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
    }
    do {
        let store = try StatsStore(path: url.path)
        try store.insert([sample(wifi, 0, rtts: [20, 20, 20])])
    }
    do {
        let again = try StatsStore(path: url.path)
        #expect(try again.interfaceSamples(from: t0, to: at(60)).count == 1)
    }
    #expect(throws: StatsError.self) { _ = try StatsStore(path: "/dossier/qui/n-existe/pas/stats.sqlite") }
}

// MARK: - Événements

@Test func eventPruningKeepsRecentAndUnreadableLines() throws {
    func line(_ date: Date) throws -> String {
        String(decoding: try JSONEncoder().encode(AppEvent(date: date, kind: .switching, severity: .good, text: "Bascule")), as: UTF8.self)
    }
    let old = try line(at(-400 * 86400)), recent = try line(at(-10 * 86400))
    let limit = at(-StatsRetention.standard.events)
    #expect(AppEvent.pruned(lines: [recent, "{illisible"], olderThan: limit) == nil, "rien à retirer : pas de réécriture")
    #expect(AppEvent.pruned(lines: [old, recent, "{illisible"], olderThan: limit) == [recent, "{illisible"])
}
