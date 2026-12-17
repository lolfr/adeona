// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — journal des événements typés (consigne du 30/11, §3 et étape 4).
// Les événements (bascule, panne, route, tunnel) sont gardés en mémoire pour l'Aperçu et le Journal,
// et CONSERVÉS sur disque pour la frise des statistiques (étape 7) : une ligne JSON par événement
// dans ~/Library/Application Support/Adeona/events.jsonl. Aucun secret n'y entre : des noms
// d'interfaces, des délais et les raisons de l'extension. Rétention : un an (CDC §10).

import Foundation
import AdeonaCore

@Observable
@MainActor
final class EventLog {
    /// Du plus ancien au plus récent.
    private(set) var events: [AppEvent] = []

    /// Au-delà, les plus anciens quittent la mémoire (le fichier, lui, garde un an).
    static let memoryLimit = 2000

    @ObservationIgnored private let fileURL: URL?

    init() {
        let directory: URL? = AppFolders.support
        if let directory {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            fileURL = directory.appendingPathComponent("events.jsonl")
        } else {
            fileURL = nil
        }
        load()
    }

    func add(_ event: AppEvent) {
        // Un événement relevé après coup (relais app fermée) porte son heure réelle, antérieure
        // aux derniers : il prend sa place dans l'ordre. Le fichier, lui, reste en ajout seul.
        let late = events.last.map { $0.date > event.date } ?? false
        events.append(event)
        if late { events.sort { $0.date < $1.date } }
        if events.count > Self.memoryLimit { events.removeFirst(events.count - Self.memoryLimit) }
        guard let fileURL, let line = try? JSONEncoder().encode(event) else { return }
        if !FileManager.default.fileExists(atPath: fileURL.path) {
            FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        }
        if let handle = try? FileHandle(forWritingTo: fileURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: line + Data("\n".utf8))
        }
    }

    /// Les `count` derniers, du plus récent au plus ancien.
    func latest(_ count: Int) -> [AppEvent] {
        Array(events.suffix(count).reversed())
    }

    /// Retire du fichier les événements de plus d'un an (CDC §10). Une fois par lancement, avant
    /// la lecture. Les lignes illisibles sont gardées (`AppEvent.pruned`).
    private func prune() {
        guard let fileURL, let text = try? String(contentsOf: fileURL, encoding: .utf8) else { return }
        let lines = text.split(separator: "\n").map(String.init)
        let limit = Date().addingTimeInterval(-StatsRetention.standard.events)
        guard let kept = AppEvent.pruned(lines: lines, olderThan: limit) else { return }
        let content = kept.isEmpty ? "" : kept.joined(separator: "\n") + "\n"
        try? content.write(to: fileURL, atomically: true, encoding: .utf8)
    }

    private func load() {
        prune()
        guard let fileURL, let data = try? Data(contentsOf: fileURL) else { return }
        let decoder = JSONDecoder()
        // Une ligne illisible (écriture interrompue) est ignorée, pas le fichier entier.
        let decoded = data.split(separator: UInt8(ascii: "\n")).compactMap { try? decoder.decode(AppEvent.self, from: Data($0)) }
        // Trié : le fichier peut contenir des événements relevés après coup (voir `add`).
        events = Array(decoded.sorted { $0.date < $1.date }.suffix(Self.memoryLimit))
    }
}
