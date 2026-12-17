// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — le dossier de l'app dans Application Support.
//
// Adeona s'appelait NetHealth jusqu'au 17/12/2026. Au premier lancement sous le nouveau nom, le
// dossier « NetHealth » (profil de site, statistiques, événements, CA des sondes) devient
// « Adeona », une seule fois et avant toute lecture : le premier qui demande le dossier déclenche
// le déplacement. Les journaux, eux, repartent dans ~/Library/Logs/Adeona ; les anciens restent
// dans ~/Library/Logs/NetHealth.

import Foundation

enum AppFolders {
    /// ~/Library/Application Support/Adeona, créé au besoin.
    static let support: URL = {
        let manager = FileManager.default
        let base = manager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appending(path: "Library/Application Support")
        let current = base.appending(path: "Adeona", directoryHint: .isDirectory)
        let previous = base.appending(path: "NetHealth", directoryHint: .isDirectory)
        if !manager.fileExists(atPath: current.path), manager.fileExists(atPath: previous.path) {
            do {
                try manager.moveItem(at: previous, to: current)
                migrated = .moved
            } catch {
                migrated = .failed(error.localizedDescription)
            }
        }
        try? manager.createDirectory(at: current, withIntermediateDirectories: true)
        return current
    }()

    enum Migration: Equatable { case none, moved, failed(String) }
    /// Ce que le premier accès a fait du dossier de NetHealth ; le journal le dit au lancement.
    nonisolated(unsafe) private(set) static var migrated: Migration = .none
}
