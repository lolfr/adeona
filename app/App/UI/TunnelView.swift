// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — page Tunnel (refonte du 12/12), trois onglets : État (en clair), Routage (accès
// à la maison, mode Voyage), Détails techniques (WireGuard tel que l'extension le rapporte).

import AdeonaCore
import SwiftUI

struct TunnelView: View {
    @Environment(AppModel.self) private var model
    @State private var pane: Pane = .state

    enum Pane: String, CaseIterable, Identifiable {
        case state, routing, technical
        var id: String { rawValue }
        var title: String {
            switch self {
            case .state: return String(localized: "État")
            case .routing: return String(localized: "Routage")
            case .technical: return String(localized: "Détails techniques")
            }
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                switch pane {
                case .state: stateTab
                case .routing: routingTab
                case .technical: technicalTab
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("Vue", selection: $pane) {
                    ForEach(Pane.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden()
            }
        }
    }

    // MARK: - État

    @ViewBuilder private var stateTab: some View {
        let state = model.state
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(headline(state)).font(.title2.weight(.bold))
                Text(explanation(state)).foregroundStyle(Theme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Toggle("Tunnel sécurisé", isOn: Binding(get: { state.tunnel != .off }, set: { model.setTunnel($0) }))
                .toggleStyle(.switch).labelsHidden()
                .disabled(model.tunnel.manager == nil)
                .accessibilityLabel("Tunnel sécurisé")
        }
        .padding(20)
        .background(Theme.panel, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.rule.opacity(0.6), lineWidth: 0.5))

        Card {
            PathDiagram(state: state, relayName: model.hubName, homeName: model.homeName,
                        homeReach: model.verdicts.sight?.home ?? .unknown)
                .padding(.vertical, 8)
        }

        if let status = model.tunnel.lastStatus, state.tunnel == .up {
            HStack(alignment: .top, spacing: 14) {
                Card("Connexion utilisée") {
                    Text(state.carrier?.displayName ?? String(localized: "Aucune en particulier")).font(.title3.weight(.semibold))
                }
                Card("Dernier contact") {
                    Text(status.lastHandshakeAge.map { String(localized: "il y a \(Int($0)) s") } ?? String(localized: "jamais"))
                        .font(.title3.weight(.semibold))
                }
                Card("Échangé") {
                    Text("\(Self.bytes(status.rxBytes)) reçus").font(.title3.weight(.semibold))
                    Text("\(Self.bytes(status.txBytes)) envoyés").foregroundStyle(Theme.secondary)
                }
            }
        }
        if let error = model.tunnel.lastError {
            Label(error, systemImage: "xmark.octagon").foregroundStyle(Theme.red)
        }
    }

    private func headline(_ state: UIState) -> String {
        switch state.tunnel {
        case .off: return String(localized: "Tunnel coupé")
        case .connecting: return String(localized: "Connexion du tunnel…")
        case .up: return state.headline == .degraded ? String(localized: "Le tunnel ne répond plus") : String(localized: "Tunnel sécurisé actif")
        }
    }

    private func explanation(_ state: UIState) -> String {
        switch state.tunnel {
        case .off:
            return model.tunnel.manager == nil
                ? String(localized: "Aucune configuration enregistrée : importez-en une dans Réglages › Tunnel.")
                : String(localized: "Le trafic vers la maison ne passe plus par le relais.")
        case .connecting: return String(localized: "Connexion à \(model.hubName)…")
        case .up: return String(localized: "Les échanges avec la maison sont chiffrés et passent par \(model.hubName).")
        }
    }

    // MARK: - Routage

    @ViewBuilder private var routingTab: some View {
        let state = model.state
        Card(PlainText.routingQuestion) {
            Picker(PlainText.routingQuestion, selection: Binding(get: { model.routing }, set: { choice in Task { await model.setRouting(choice) } })) {
                ForEach(HubRouting.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().frame(maxWidth: 360)
            .disabled(state.tunnel != .up)
            Text(PlainText.routingHelp(model.routing)).foregroundStyle(Theme.secondary)
            HStack(spacing: 4) {
                Text("Actuellement :").foregroundStyle(Theme.secondary)
                Text(PlainText.routeTitle(tunnel: state.tunnel, routing: model.routing, splitOn: model.tunnel.splitRoutes))
                    .fontWeight(.semibold)
            }
            Text(PlainText.routeSentence(tunnel: state.tunnel, routing: model.routing, splitOn: model.tunnel.splitRoutes))
                .font(.callout).foregroundStyle(Theme.secondary)
        }
        Card { VoyageToggle() }
    }

    // MARK: - Détails techniques

    @ViewBuilder private var technicalTab: some View {
        Card {
            if let status = model.tunnel.lastStatus {
                let form = TunnelForm(document: WgQuickDocument(text: model.tunnel.wgQuickConfig), hubNetwork: SiteProfileStore.shared.profile.hub?.network)
                Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 10) {
                    TechRow("Protocole", "WireGuard (wireguard-go \(status.backendVersion))")
                    TechRow("Clé publique du pair", status.peerPublicKey ?? "—")
                    TechRow("Point d'accès", status.endpoint ?? "—")
                    TechRow("Attaché à", pinned(status.boundIfIndex))
                    TechRow("Dernier handshake", status.lastHandshakeAge.map { String(localized: "il y a \(Int($0)) s") } ?? String(localized: "jamais"))
                    TechRow("Trafic", "↓ \(Self.bytes(status.rxBytes)) · ↑ \(Self.bytes(status.txBytes))")
                    TechRow("Préfixes vers la maison", split(form))
                    TechRow("Interface du tunnel", status.utunName ?? "—")
                    TechRow("Extension", String(localized: "version \(status.extensionBuild ?? "?") · \(model.sysext.state.displayLabel)"))
                }
            } else {
                Text(model.tunnel.manager == nil ? "Aucune configuration enregistrée." : "Tunnel coupé : l'extension ne rapporte rien.")
                    .foregroundStyle(Theme.secondary)
            }
            if let error = model.tunnel.lastError {
                Text(error).font(.callout).foregroundStyle(Theme.red)
            }
        }
        SettingsLink { Text("Modifier la configuration…") }
    }

    private func pinned(_ index: UInt32) -> String {
        guard index != 0 else { return String(localized: "rien (route par défaut)") }
        guard let info = model.interfaces.infos.first(where: { $0.index == index }) else { return String(localized: "interface \(index) (disparue ?)") }
        return "\(info.displayName) · \(info.name)"
    }

    private func split(_ form: TunnelForm) -> String {
        guard !form.splitPrefixes.isEmpty else { return String(localized: "aucun préfixe") }
        let prefixes = form.splitPrefixes.joined(separator: ", ")
        switch model.tunnel.splitRoutes {
        case .some(true): return String(localized: "\(prefixes) · annoncés")
        case .some(false): return String(localized: "\(prefixes) · retirés")
        case .none: return prefixes
        }
    }

    static func bytes(_ value: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(value), countStyle: .binary)
    }
}

/// Ce Mac → Relais → Maison, avec le temps de réponse du premier tronçon.
private struct PathDiagram: View {
    let state: UIState
    let relayName: String
    let homeName: String
    let homeReach: Reach

    var body: some View {
        let up = state.tunnel == .up && state.headline != .degraded
        HStack(alignment: .top, spacing: 0) {
            node("laptopcomputer", String(localized: "Ce Mac"), state.carrier.map { String(localized: "par \($0.displayName)") } ?? "—", active: true)
            segment(up, caption: up ? state.rttMs.map { String(localized: "chiffré · \(Int($0.rounded())) ms") } ?? String(localized: "chiffré")
                                    : String(localized: "coupé"))
            node("server.rack", String(localized: "Relais"), relayName, active: up)
            segment(up && homeReach == .ok, caption: homeReach == .ok ? String(localized: "en ligne")
                                                     : (homeReach == .ko ? String(localized: "ne répond pas") : String(localized: "non mesuré")))
            node("house", homeName, homeReach == .ok ? String(localized: "en ligne") : "—", active: homeReach == .ok)
        }
        .frame(maxWidth: .infinity)
    }

    private func node(_ symbol: String, _ title: String, _ caption: String, active: Bool) -> some View {
        VStack(spacing: 6) {
            Image(systemName: symbol).font(.system(size: 22))
                .foregroundStyle(active ? Color.accentColor : Theme.inactive)
                .frame(height: 28)
            Text(title).fontWeight(.semibold)
            Text(caption).font(.caption).foregroundStyle(Theme.secondary).lineLimit(1)
        }
        .frame(width: 120)
    }

    private func segment(_ on: Bool, caption: String) -> some View {
        VStack(spacing: 6) {
            Capsule().fill(on ? Color.accentColor : Theme.inactive).frame(height: 3)
            Text(caption).font(.caption).foregroundStyle(Theme.secondary)
        }
        .padding(.top, 12)
        .frame(maxWidth: .infinity)
    }
}
