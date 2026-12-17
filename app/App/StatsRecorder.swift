// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — statistiques, lot 1 : l'enregistrement (CDC F4 et §10, cadrage
// du 06/12). Le modèle, les agrégats et le dépôt SQLite
// vivent dans AdeonaCore (`StatsStore`, testés) ; ce fichier choisit l'emplacement du dépôt,
// y écrit un tour toutes les 30 s et l'entretient une fois par heure.
//
// Dépôt : ~/Library/Application Support/Adeona/stats.sqlite. Aucun secret n'y entre : des noms
// de services réseau, des compteurs d'échos et des temps de réponse.
// Les statistiques ne doivent jamais gêner le reste : dépôt illisible ou écriture refusée, l'app
// continue sans elles et le dit une fois dans le journal.

import Foundation
import AdeonaCore

@Observable
@MainActor
final class StatsRecorder {
    /// Le dépôt est ouvert et accepte les écritures.
    private(set) var isRecording = false
    /// Heure du dernier tour écrit.
    private(set) var lastWriteAt: Date?

    @ObservationIgnored private var store: StatsStore?
    @ObservationIgnored private var window = TunnelWindow()
    @ObservationIgnored private var lastMaintenance: Date?
    @ObservationIgnored private weak var journal: Journal?

    /// Entretien (agrégats horaires, purge) : au premier tour, puis toutes les heures.
    static let maintenanceInterval: TimeInterval = 3600

    static var storeURL: URL? {
        AppFolders.support.appendingPathComponent("stats.sqlite")
    }

    func open(journal: Journal) {
        self.journal = journal
        guard store == nil, let url = Self.storeURL else { return }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            store = try StatsStore(path: url.path)
            isRecording = true
            journal.log("statistiques : dépôt ouvert · \(url.lastPathComponent)")
        } catch {
            journal.log("statistiques : dépôt inutilisable, rien ne sera enregistré (\(error))")
        }
    }

    /// Tout ce que la page Statistiques affiche pour une période (lot 2). Lecture seule.
    func snapshot(period: StatsPeriod, events: [AppEvent]) throws -> StatsSnapshot? {
        try store?.snapshot(period: period, now: Date(), events: events)
    }

    /// Un test de débit fini (F6). Rend faux si le dépôt n'est pas ouvert ou refuse l'écriture.
    @discardableResult
    func record(_ result: SpeedtestResult) -> Bool {
        guard let store else { return false }
        do {
            try store.insert(result)
            return true
        } catch {
            journal?.log("statistiques : test de débit non enregistré (\(error))")
            return false
        }
    }

    /// Tests de débit de la période, le plus récent d'abord, et le dernier de chaque service.
    func speedtests(period: StatsPeriod) throws -> (inPeriod: [SpeedtestResult], latest: [SpeedtestResult]) {
        guard let store else { return ([], []) }
        let now = Date()
        return (try store.speedtests(from: now.addingTimeInterval(-period.duration), to: now.addingTimeInterval(1)),
                try store.latestSpeedtests())
    }

    /// Un écho de la surveillance par le tunnel : son RTT, ou `nil` s'il est perdu.
    func noteTunnelEcho(_ rttMs: Double?) {
        guard store != nil else { return }
        window.note(rttMs)
    }

    /// Un tour de la sonde du score : une ligne par interface vue, et le résumé des échos du tunnel
    /// reçus depuis le tour précédent (aucune ligne s'il n'y en a pas eu).
    func record(interfaces: [InterfaceInfo], rounds: [UInt32: ProbeRound], carrierIndex: UInt32?,
                scores: [UInt32: Int], carrierService: String?, route: StatsRoute?) {
        guard let store else { return }
        let now = Date()
        // Les « autres » (Bluetooth PAN, pont Thunderbolt) n'entrent que s'ils sont utilisables,
        // comme dans l'icône.
        let samples = interfaces.filter { $0.kind != .other || $0.isUsable }.map { info in
            InterfaceSample(info: info, round: rounds[info.index], carrier: info.index == carrierIndex,
                            score: scores[info.index], at: now)
        }
        do {
            try store.insert(samples)
            if let tunnel = window.flush(at: now, carrierService: carrierService, route: route) {
                try store.insert(tunnel)
            }
            lastWriteAt = now
            if lastMaintenance.map({ now.timeIntervalSince($0) >= Self.maintenanceInterval }) ?? true {
                lastMaintenance = now
                let done = try store.maintain(now: now)
                if done.hoursWritten > 0 || done.rowsPurged > 0 {
                    journal?.log("statistiques : \(done.hoursWritten) agrégat(s) horaire(s) écrit(s), \(done.rowsPurged) ligne(s) retirée(s)")
                }
            }
        } catch {
            // Une seule ligne de journal, puis on arrête d'écrire : pas une erreur toutes les 30 s.
            journal?.log("statistiques : écriture refusée, enregistrement arrêté (\(error))")
            self.store = nil
            isRecording = false
        }
    }
}
