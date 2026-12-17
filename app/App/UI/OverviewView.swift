// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — page Aperçu, refonte du 12/12 : une phrase d'état, trois tuiles, les connexions,
// le comportement en cas de panne, l'activité récente. Les détails techniques sont dans les pages
// Connexions et Tunnel. Les commandes sont liées au même modèle que le menu : elles restent
// synchronisées. Textes : AdeonaCore (`PlainText`, testé). Jamais de donnée factice.

import AdeonaCore
import SwiftUI

struct OverviewView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let state = model.state
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                StatusHero(state: state)
                if model.verdicts.verdict.isTrouble {
                    OutageCard()
                }
                ForEach(Array(otherTrouble.enumerated()), id: \.offset) { _, line in
                    SmallLine(line)
                }
                tiles(state)
                // Les deux cartes prennent la hauteur de la plus haute ; les lignes restent en haut et
                // la liste s'allonge vers le bas quand une connexion apparaît.
                HStack(alignment: .top, spacing: 14) {
                    ConnectionsCard(state: state).frame(minWidth: 0, maxWidth: .infinity)
                    FailoverCard().frame(width: 300)
                }
                .fixedSize(horizontal: false, vertical: true)
                activity
            }
            .padding(24)
        }
        .toolbar {
            ToolbarItem {
                SettingsLink { Label("Réglages", systemImage: "gearshape") }
            }
        }
    }

    /// Lignes de trouble hors verdict (retour refusé) : le verdict a sa propre carte.
    private var otherTrouble: [LineText] {
        let verdictLine = VerdictText.line(model.verdicts.verdict)
        return model.troubleLines.filter { $0 != verdictLine }
    }

    // MARK: Tuiles

    private func tiles(_ state: UIState) -> some View {
        let current = state.rows.first(where: \.isCarrier) ?? state.rows.first(where: \.isDirect)
        return HStack(alignment: .top, spacing: 14) {
            Card("Connexion utilisée") {
                if let current {
                    Text(current.info.displayName).font(.title3.weight(.semibold))
                    QualityLabel(quality: Quality.of(current))
                    Text(PlainText.shortMeasures(current.metrics)).font(.callout).foregroundStyle(Theme.secondary)
                } else {
                    Text("Aucune").font(.title3.weight(.semibold))
                    Text("Aucune connexion utilisable.").font(.callout).foregroundStyle(Theme.secondary)
                }
            }
            Card("Tunnel sécurisé") {
                Text(tunnelTitle(state)).font(.title3.weight(.semibold))
                if state.tunnel == .up {
                    if let rtt = state.rttMs, state.headline != .degraded {
                        Label("Répond en \(Int(rtt.rounded())) ms", systemImage: "circle.fill")
                            .labelStyle(DotLabelStyle(tint: Theme.green))
                    } else if state.headline == .degraded {
                        Label("Ne répond plus", systemImage: "circle.fill").labelStyle(DotLabelStyle(tint: Theme.red))
                    }
                }
                Text(model.hubName).font(.callout).foregroundStyle(Theme.secondary)
            }
            Card("Accès à la maison") {
                Text(PlainText.routeTitle(tunnel: state.tunnel, routing: model.routing, splitOn: model.tunnel.splitRoutes))
                    .font(.title3.weight(.semibold))
                Text(PlainText.routeSentence(tunnel: state.tunnel, routing: model.routing, splitOn: model.tunnel.splitRoutes))
                    .font(.callout).foregroundStyle(Theme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func tunnelTitle(_ state: UIState) -> String {
        switch state.tunnel {
        case .off: return String(localized: "Coupé")
        case .connecting: return String(localized: "Connexion…")
        case .up: return state.headline == .degraded ? String(localized: "En panne") : String(localized: "Actif via le relais")
        }
    }

    // MARK: Activité récente

    private var activity: some View {
        Card {
            HStack {
                Text("Activité récente").font(.headline)
                Spacer()
                Button("Tout le journal") { model.mainPage = .journal }
                    .buttonStyle(.link)
            }
            let latest = model.events.latest(4)
            if latest.isEmpty {
                Text("Rien à signaler pour l'instant.").foregroundStyle(Theme.secondary)
            }
            ForEach(latest) { event in EventRow(event: event, withDate: false) }
        }
    }
}

// MARK: - Bandeau d'état

private struct StatusHero: View {
    @Environment(AppModel.self) private var model
    let state: UIState

    var body: some View {
        HStack(alignment: .center, spacing: 18) {
            HeadlineBadge(headline: state.headline)
            VStack(alignment: .leading, spacing: 4) {
                Text(PlainText.title(state.headline)).font(.title.weight(.bold))
                summary
                if let phase = state.switchPhase {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        SmallLine(PlainText.switchStep(phase, previousName: state.carrier?.displayName))
                    }
                    .padding(.top, 4)
                }
                if model.tunnel.manager == nil {
                    HStack {
                        Text("Aucune configuration du tunnel.").foregroundStyle(Theme.secondary)
                        SettingsLink { Text("Configurer…") }
                    }
                    .font(.callout)
                }
            }
            Spacer(minLength: 12)
            Toggle("Tunnel sécurisé", isOn: Binding(get: { state.tunnel != .off }, set: { model.setTunnel($0) }))
                .toggleStyle(.switch)
                .disabled(model.tunnel.manager == nil)
                .fixedSize()
        }
        .padding(20)
        .background(Theme.panel, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.rule.opacity(0.6), lineWidth: 0.5))
    }

    /// « muet depuis n s » avance seul : la phrase se relit chaque seconde quand le tunnel est en panne.
    @ViewBuilder private var summary: some View {
        if state.headline == .degraded {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                sentence(PlainText.summary(state, mode: model.surveillance.mode, mutedSeconds: model.mutedSeconds))
            }
        } else {
            sentence(PlainText.summary(state, mode: model.surveillance.mode))
        }
    }

    private func sentence(_ text: String) -> some View {
        Text(text).foregroundStyle(Theme.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Où se situe la panne (F8)

struct OutageCard: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let verdict = model.verdicts.verdict
        Card("Où se situe la panne ?") {
            if let sight = model.verdicts.sight {
                HopChain(hops: PlainText.hops(sight, verdict: verdict, homeName: model.homeName)).padding(.vertical, 6)
            }
            if let diagnosis = PlainText.diagnosis(verdict) {
                Text(diagnosis)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.color(for: verdict.place == .undetermined ? .warning : .bad).opacity(0.1),
                                in: RoundedRectangle(cornerRadius: 7))
                    .help(verdict.sentence)
            }
        }
    }
}

/// Ce réseau → Internet → Relais → Tunnel → Maison, chaque étape avec son symbole.
struct HopChain: View {
    let hops: [PlainText.Hop]

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(Array(hops.enumerated()), id: \.element.id) { index, hop in
                if index > 0 {
                    link(hops[index - 1].status == .ok && hop.status == .ok ? .ok : hop.status)
                }
                VStack(spacing: 5) {
                    Image(systemName: symbol(hop.status))
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(tint(hop.status))
                        .frame(width: 32, height: 32)
                        .background(tint(hop.status).opacity(0.14), in: Circle())
                    Text(hop.name).font(.callout.weight(.semibold))
                    Text(hop.caption).font(.caption).foregroundStyle(hop.status == .failing ? Theme.red : Theme.secondary)
                }
                .frame(width: 96)
                .accessibilityElement(children: .combine)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func link(_ status: PlainText.Hop.Status) -> some View {
        Rectangle()
            .fill(tint(status))
            .frame(height: 2)
            .opacity(status == .unknown ? 0.4 : 1)
            .padding(.top, 15)
            .frame(maxWidth: .infinity)
            .accessibilityHidden(true)
    }

    private func symbol(_ status: PlainText.Hop.Status) -> String {
        switch status {
        case .ok: return "checkmark"
        case .failing: return "xmark"
        case .unknown: return "questionmark"
        }
    }

    private func tint(_ status: PlainText.Hop.Status) -> Color {
        switch status {
        case .ok: return Theme.green
        case .failing: return Theme.red
        case .unknown: return Theme.secondary
        }
    }
}

// MARK: - Connexions disponibles

private struct ConnectionsCard: View {
    @Environment(AppModel.self) private var model
    let state: UIState

    var body: some View {
        Card(fillHeight: true) {
            HStack {
                Text("Connexions disponibles").font(.headline)
                Spacer()
                Button("Détails") { model.mainPage = .connections }.buttonStyle(.link)
            }
            ForEach(state.rows) { row in
                Divider()
                ConnectionLine(row: row, state: state)
            }
        }
    }
}

/// Une connexion : nom, rôle, qualité, et le bouton « Utiliser » quand la bascule est possible.
struct ConnectionLine: View {
    @Environment(AppModel.self) private var model
    let row: UIState.Row
    let state: UIState

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: row.info.kind.symbol).frame(width: 20).foregroundStyle(Theme.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.info.displayName).fontWeight(.medium).lineLimit(1)
                secondLine
            }
            Spacer()
            if row.isCarrier { Tag(text: "En cours") }
            QualityLabel(quality: Quality.of(row)).frame(width: 130, alignment: .leading)
            Group {
                if MenuText.canSwitch(to: row, in: state) {
                    Button("Utiliser") { Task { await model.switchTunnel(to: row.info.index) } }
                        .accessibilityLabel("Faire passer le tunnel par \(row.info.displayName)")
                }
            }
            // Largeur fixe, hauteur de la ligne : rien ne s'étire quand le bouton est absent.
            .frame(width: 76, alignment: .trailing)
        }
        .foregroundStyle(row.info.isUsable ? Theme.text : Theme.inactive)
        .padding(.vertical, 2)
    }

    @ViewBuilder private var secondLine: some View {
        if row.isSwitchTarget, let phase = state.switchPhase {
            SmallLine(PlainText.switchStep(phase, previousName: state.carrier?.displayName))
        } else if let result = model.switchResult, result.target == row.info.index {
            SmallLine(result.line)
        } else {
            Text(PlainText.role(row, in: state, order: model.prefs.fallbackOrder))
                .font(.caption).foregroundStyle(Theme.secondary)
        }
    }
}

// MARK: - En cas de panne

private struct FailoverCard: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var surveillance = model.surveillance
        Card("En cas de panne", fillHeight: true) {
            Picker("En cas de panne", selection: $surveillance.mode) {
                ForEach(PlainText.modes, id: \.self) { Text(PlainText.modeLabel($0)).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden()
            Text(PlainText.modeHelp(surveillance.mode, order: model.prefs.fallbackOrder))
                .font(.callout).foregroundStyle(Theme.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Divider().padding(.vertical, 4)
            VoyageToggle()
        }
    }
}

/// Interrupteur du mode Voyage et son état, partagé par l'Aperçu et la page Tunnel.
struct VoyageToggle: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle(isOn: Binding(get: { model.tunnel.voyageWanted }, set: { model.setVoyage($0) })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(PlainText.voyageTitle).fontWeight(.medium)
                    Text(PlainText.voyageHelp).font(.caption).foregroundStyle(Theme.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .toggleStyle(.switch)
            .disabled(model.tunnel.manager == nil)
            if model.voyagePhase != .off {
                SmallLine(VoyageText.line(model.voyagePhase))
            }
        }
    }
}

/// Pastille de couleur devant un texte (la couleur double le texte, ne le remplace pas).
struct DotLabelStyle: LabelStyle {
    let tint: Color

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) {
            configuration.icon.font(.system(size: 7)).foregroundStyle(tint)
            configuration.title
        }
        .font(.callout)
    }
}
