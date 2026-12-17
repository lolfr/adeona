// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — page Journal de la fenêtre (consigne du 30/11, §6.1 et étape 4) : les événements
// typés, filtrables, en heure locale, exportables en CSV (horodatage UTC dans le fichier).
// Refonte du 12/12 : filtres en onglets dans la barre d'outils, recherche, catégories en clair.

import AppKit
import AdeonaCore
import SwiftUI
import UniformTypeIdentifiers

struct JournalView: View {
    @Environment(AppModel.self) private var model
    /// `nil` = tous les types.
    @State private var filter: AppEvent.Kind?
    @State private var search = ""
    @State private var message: String?

    var body: some View {
        let query = search.trimmingCharacters(in: .whitespaces)
        let shown = model.events.events
            .filter { filter == nil || $0.kind == filter }
            .filter { query.isEmpty || $0.text.localizedCaseInsensitiveContains(query) }
            .reversed()
        VStack(alignment: .leading, spacing: 0) {
            if shown.isEmpty {
                ContentUnavailableView(query.isEmpty ? "Aucun événement" : "Aucun résultat",
                                       systemImage: "list.bullet.rectangle",
                                       description: Text(query.isEmpty
                                                         ? "Un changement de connexion, une panne ou un changement d'accès à la maison s'inscrira ici."
                                                         : "Aucun événement ne contient « \(query) »."))
            } else {
                List(Array(shown)) { event in
                    EventRow(event: event, withDate: true).padding(.vertical, 2)
                }
                .listStyle(.inset(alternatesRowBackgrounds: true))
            }
            Divider()
            HStack {
                Text(message ?? (shown.count > 1 ? String(localized: "\(shown.count) événements")
                                                 : String(localized: "\(shown.count) événement")))
                    .font(.callout).foregroundStyle(Theme.secondary)
                Spacer()
                Button("Exporter en CSV…") { export(Array(shown.reversed())) }.disabled(shown.isEmpty)
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
        }
        .searchable(text: $search, placement: .toolbar, prompt: "Rechercher")
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("Type d'événement", selection: $filter) {
                    Text("Tout").tag(AppEvent.Kind?.none)
                    ForEach(AppEvent.Kind.allCases, id: \.self) { Text(PlainText.eventKind($0)).tag(AppEvent.Kind?.some($0)) }
                }
                .pickerStyle(.segmented).labelsHidden()
            }
        }
    }

    /// Exporte ce qui est affiché (filtre et recherche s'appliquent), du plus ancien au plus récent.
    private func export(_ events: [AppEvent]) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "adeona-journal.csv"
        panel.allowedContentTypes = [.commaSeparatedText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try AppEvent.csv(events).write(to: url, atomically: true, encoding: .utf8)
            let file = url.lastPathComponent
            message = events.count > 1 ? String(localized: "\(events.count) événements exportés dans \(file).")
                                       : String(localized: "\(events.count) événement exporté dans \(file).")
        } catch {
            message = String(localized: "Export impossible : \(error.localizedDescription)")
        }
    }
}
