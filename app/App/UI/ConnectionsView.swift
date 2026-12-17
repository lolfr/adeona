// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — page Connexions (refonte du 12/12) : la liste des interfaces à gauche, la fiche
// de celle qui est choisie à droite, en trois onglets. Résumé en clair ; Historique (ses
// événements) ; Détails techniques (nom BSD, adresses, score, médiane, gigue).

import AdeonaCore
import SwiftUI

struct ConnectionsView: View {
    @Environment(AppModel.self) private var model
    @State private var selection: UInt32?
    @State private var tab: Pane = .summary

    enum Pane: String, CaseIterable, Identifiable {
        case summary, history, technical
        var id: String { rawValue }
        var title: String {
            switch self {
            case .summary: return String(localized: "Résumé")
            case .history: return String(localized: "Historique")
            case .technical: return String(localized: "Détails techniques")
            }
        }
    }

    var body: some View {
        let state = model.state
        let rows = state.rows.filter { $0.info.kind != .other || $0.info.isUsable }
        let selected = rows.first { $0.info.index == selection } ?? rows.first(where: \.isCarrier) ?? rows.first

        HStack(spacing: 0) {
            List(selection: $selection) {
                ForEach(rows) { row in
                    ConnectionListRow(row: row, state: state).tag(Optional(row.info.index))
                }
            }
            .listStyle(.inset)
            .frame(width: 260)
            .safeAreaInset(edge: .bottom) {
                Text("L'ordre de secours se règle dans Réglages › Surveillance.")
                    .font(.caption).foregroundStyle(Theme.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
            Divider()
            Group {
                if let selected {
                    ConnectionDetail(row: selected, state: state, tab: tab)
                } else {
                    ContentUnavailableView("Aucune connexion", systemImage: "wifi.slash",
                                           description: Text("Branchez un câble, rejoignez un Wi-Fi ou partagez la connexion d'un iPhone."))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("Vue", selection: $tab) {
                    ForEach(Pane.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden()
            }
        }
    }
}

private struct ConnectionListRow: View {
    @Environment(AppModel.self) private var model
    let row: UIState.Row
    let state: UIState

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: row.info.kind.symbol).frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.info.displayName).fontWeight(.medium).lineLimit(1)
                Text(PlainText.role(row, in: state, order: model.prefs.fallbackOrder) + " · " + Quality.of(row).label)
                    .font(.caption).foregroundStyle(Theme.secondary)
            }
            Spacer()
            QualityMeter(quality: Quality.of(row))
        }
        .padding(.vertical, 4)
        .foregroundStyle(row.info.isUsable ? Theme.text : Theme.inactive)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(MenuText.accessibility(row))
    }
}

private struct ConnectionDetail: View {
    @Environment(AppModel.self) private var model
    let row: UIState.Row
    let state: UIState
    let tab: ConnectionsView.Pane

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header
                switch tab {
                case .summary: summary
                case .history: history
                case .technical: technical
                }
            }
            .padding(28)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var header: some View {
        HStack(spacing: 14) {
            Image(systemName: row.info.kind.symbol)
                .font(.system(size: 22))
                .foregroundStyle(Color.accentColor)
                .frame(width: 46, height: 46)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 11))
            VStack(alignment: .leading, spacing: 2) {
                Text(row.info.displayName).font(.title2.weight(.bold))
                Text(PlainText.role(row, in: state, order: model.prefs.fallbackOrder))
                    .foregroundStyle(Theme.secondary)
            }
            Spacer()
            if row.isCarrier { Tag(text: "En cours") }
        }
    }

    // MARK: Résumé

    private var summary: some View {
        let metrics = row.metrics
        let quality = Quality.of(row)
        return VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 14) {
                Card("Qualité") {
                    Text(quality.label).font(.title2.weight(.bold))
                        .foregroundStyle(quality.tone == .neutral ? Theme.text : Theme.color(for: quality.tone))
                    Text(row.score.map { String(localized: "\($0) sur 100") } ?? String(localized: "Pas encore de note")).font(.callout).foregroundStyle(Theme.secondary)
                }
                Card("Réactivité") {
                    Text(metrics?.rttMs.map { "\(Int($0.rounded())) ms" } ?? "—").font(.title2.weight(.bold))
                    Text(PlainText.responseComment(metrics?.rttMs)).font(.callout).foregroundStyle(Theme.secondary)
                }
                Card("Stabilité") {
                    Text(PlainText.lossText(metrics?.lossPct)).font(.title2.weight(.bold))
                    Text("Sur les 10 dernières minutes").font(.callout).foregroundStyle(Theme.secondary)
                }
            }
            Card("Réactivité sur 10 minutes") {
                if let history = metrics?.history, history.compactMap({ $0 }).count > 1 {
                    Sparkline(values: history).frame(height: 60)
                        .accessibilityLabel("Temps de réponse sur 10 minutes")
                } else {
                    Text("Pas encore assez de mesures.").foregroundStyle(Theme.secondary)
                }
            }
            if metrics?.flooredByTunnel == true {
                Text("Cette connexion ne répond pas au test direct, mais le tunnel passe : sa note vient du temps de réponse du tunnel.")
                    .font(.callout).foregroundStyle(Theme.secondary)
            }
            HStack {
                Button("Utiliser cette connexion") { Task { await model.switchTunnel(to: row.info.index) } }
                    .buttonStyle(.borderedProminent)
                    .disabled(!MenuText.canSwitch(to: row, in: state))
                if row.isSwitchTarget, let phase = state.switchPhase {
                    ProgressView().controlSize(.small)
                    SmallLine(PlainText.switchStep(phase, previousName: state.carrier?.displayName))
                } else if let result = model.switchResult, result.target == row.info.index {
                    SmallLine(result.line)
                }
            }
        }
    }

    // MARK: Historique

    private var history: some View {
        let name = row.info.displayName
        let events = model.events.events
            .filter { $0.detail?.from == name || $0.detail?.to == name || $0.text.contains(name) }
            .suffix(30).reversed()
        return VStack(alignment: .leading, spacing: 10) {
            if events.isEmpty {
                Text("Aucun événement pour cette connexion.").foregroundStyle(Theme.secondary)
            }
            ForEach(Array(events)) { event in
                EventRow(event: event, withDate: true)
                Divider()
            }
            Button("Voir les statistiques") { model.mainPage = .statistics }.buttonStyle(.link)
        }
    }

    // MARK: Détails techniques

    private var technical: some View {
        let metrics = row.metrics
        let net = model.interfaces.interfaces.first { $0.index == row.info.index }
        return Card {
            Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 10) {
                TechRow("Interface", "\(row.info.name) (index \(row.info.index))")
                TechRow("Famille", row.info.kind.label + (row.info.kind.isMetered ? String(localized: " · au forfait") : ""))
                TechRow("IPv4", net.map { $0.ipv4.isEmpty ? "—" : $0.ipv4.joined(separator: ", ") } ?? "—")
                TechRow("IPv6", net.map { $0.ipv6.isEmpty ? "—" : $0.ipv6.joined(separator: ", ") } ?? "—")
                TechRow("Score", row.score.map { "\($0) / 100" } ?? "—")
                TechRow("RTT médian (10 min)", metrics?.rttMs.map(Self.milliseconds) ?? "—")
                TechRow("Gigue", metrics?.jitterMs.map(Self.milliseconds) ?? "—")
                TechRow("Perte", MenuText.loss(metrics))
                TechRow("Tours mesurés", metrics.map { "\($0.rounds)" } ?? "0")
                TechRow("Trafic direct", row.isDirect ? String(localized: "oui (interface principale du système)") : String(localized: "non"))
            }
            Text(MenuText.scoreHelp).font(.caption).foregroundStyle(Theme.secondary).padding(.top, 6)
        }
    }

    /// « 12,5 ms » ou « 12.5 ms » selon la langue (I7).
    private static func milliseconds(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(1))) + " ms"
    }
}
