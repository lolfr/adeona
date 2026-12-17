// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — l'app : un agent de barre des menus, trois scènes (consigne du 30/11, §2).
//   · icône et menu     MenuBarExtra            ce qui se décide dans l'instant
//   · fenêtre           Window « Adeona »    aperçu, connexions, tunnel, statistiques, journal
//   · réglages          Settings (⌘,)           six onglets
//   · banc d'essai      Window « Banc d'essai » le spike zéro tel quel (protocole §13.3, « brut », CSV)

import AdeonaCore
import SwiftUI

@main
struct AdeonaApp: App {
    /// Source de vérité : tient les objets du moteur et vit sans fenêtre.
    @State private var model = AppModel()

    var body: some Scene {
        MenuBarExtra {
            MenuView().modifier(OnlyWhenShown())
                .modifier(Engine(model: model))
        } label: {
            MenuBarLabel(model: model)
        }
        .menuBarExtraStyle(.window)

        Window(Text(verbatim: "Adeona"), id: "main") {
            MainWindow()
                .modifier(OnlyWhenShown())
                .modifier(Engine(model: model))
                .modifier(DockPresence())
        }
        .defaultSize(width: 1080, height: 720)

        // Réglages (⌘,) : fenêtre standard de macOS à onglets (refonte du 12/12).
        Settings {
            SettingsView()
                .modifier(OnlyWhenShown())
                .modifier(Engine(model: model))
                .modifier(DockPresence())
        }

        Window("Banc d'essai", id: "bench") {
            BenchView()
                .modifier(OnlyWhenShown())
                .modifier(Engine(model: model))
                .modifier(DockPresence())
                .frame(minWidth: 760, minHeight: 720)
        }
        .defaultSize(width: 860, height: 900)
    }
}

/// Injecte le modèle et les objets du moteur dans une scène (le banc d'essai lit ces derniers).
struct Engine: ViewModifier {
    let model: AppModel

    func body(content: Content) -> some View {
        content
            .environment(model)
            .environment(model.sysext)
            .environment(model.tunnel)
            .environment(model.interfaces)
            .environment(model.journal)
            .environment(model.surveillance)
    }
}

/// Journal d'événements affiché dans l'UI et copié dans le fichier de sortie du protocole.
@Observable
@MainActor
final class Journal {
    private(set) var lines: [String] = []

    func log(_ message: String) {
        let stamp = ISO8601DateFormatter.journal.string(from: Date())
        let line = "\(stamp)  \(message)"
        lines.append(line)
        if lines.count > 2000 { lines.removeFirst(lines.count - 2000) }
        persist(line)
    }

    // Le journal est aussi écrit sur disque, un fichier par jour (UTC) : le 30/11, un refus au
    // pré-vol n'a pas pu être diagnostiqué après coup, le détail n'existant qu'en mémoire.
    // ~/Library/Logs/Adeona/journal-AAAA-MM-JJ.log. Aucun secret n'y entre (la configuration
    // wg-quick n'est jamais journalisée) : interfaces, endpoint, délais, raisons.
    @ObservationIgnored private let directory: URL = {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Adeona", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    private func persist(_ line: String) {
        // Les dix premiers caractères de l'horodatage ISO sont la date.
        let url = directory.appendingPathComponent("journal-\(line.prefix(10)).log")
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data((line + "\n").utf8))
        }
    }

    var text: String { lines.joined(separator: "\n") }
}

extension ISO8601DateFormatter {
    /// UTC, millisecondes (convention CDC §10.2).
    static let journal: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
}
