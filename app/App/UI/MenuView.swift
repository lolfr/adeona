// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — menu de la barre des menus (consigne du 30/11, §5 ; refonte du 12/12).
// Ce qui se décide dans l'instant : le tunnel, le mode Voyage, la connexion, le comportement en
// cas de panne. Présentation d'un menu macOS : en-tête d'état, sections séparées, raccourcis en
// fin de ligne. La ligne « Trafic direct » et son confirmateur (§5.7) sont dans DirectConfirmView.swift.
//
// Les vues ne décident rien : textes et règles viennent de AdeonaCore (`PlainText`, `MenuText`,
// testés).

import AdeonaCore
import SwiftUI

struct MenuView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        let state = model.state
        VStack(alignment: .leading, spacing: 0) {
            header(state)
            separator
            if !model.troubleLines.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    if let diagnosis = PlainText.diagnosis(model.verdicts.verdict) {
                        SmallLine(LineText(diagnosis, model.verdicts.verdict.place == .undetermined ? .warning : .bad))
                    }
                    ForEach(Array(otherTrouble.enumerated()), id: \.offset) { _, line in SmallLine(line) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .menuPadding()
                separator
            }
            TunnelBlock(state: state)
            separator
            if model.directConfirm != nil {
                // Le confirmateur remplace les blocs Connexion et Panne (§5.7).
                DirectConfirmView(state: state)
            } else {
                ConnectionsBlock(state: state)
                DirectLine(state: state)
                separator
                ModeBlock(state: state)
            }
            separator
            StatusLine(state: state)
            separator
            footer
        }
        .padding(.vertical, 4)
        .frame(width: 320)
    }

    /// Lignes de trouble hors verdict (retour refusé) : le verdict est dit en clair au-dessus.
    private var otherTrouble: [LineText] {
        let verdictLine = VerdictText.line(model.verdicts.verdict)
        return model.troubleLines.filter { $0 != verdictLine }
    }

    private var separator: some View { Divider().padding(.horizontal, 12).padding(.vertical, 4) }

    private func header(_ state: UIState) -> some View {
        HStack(spacing: 10) {
            HeadlineBadge(headline: state.headline, size: 30)
            VStack(alignment: .leading, spacing: 1) {
                Text(PlainText.title(state.headline)).fontWeight(.semibold)
                Text(headerDetail(state)).font(.caption).foregroundStyle(Theme.secondary).lineLimit(1)
            }
            Spacer()
        }
        .menuPadding()
    }

    private func headerDetail(_ state: UIState) -> String {
        let link = (state.carrier ?? state.direct)?.displayName ?? String(localized: "aucune connexion")
        guard state.tunnel == .up, let rtt = state.rttMs, state.headline != .degraded else { return link }
        return String(localized: "\(link) · tunnel \(Int(rtt.rounded())) ms")
    }

    private var footer: some View {
        VStack(spacing: 0) {
            MenuRow("Ouvrir Adeona…", shortcut: "⌘O") { open(.overview) }
                .keyboardShortcut("o")
            MenuRow("Réglages…", shortcut: "⌘,") {
                openSettings()
                NSApp.activate(ignoringOtherApps: true)
            }
            .keyboardShortcut(",")
            Divider().padding(.horizontal, 12).padding(.vertical, 4)
            MenuRow("Quitter Adeona", shortcut: "⌘Q") { NSApp.terminate(nil) }
                .keyboardShortcut("q")
                .help("Le tunnel reste monté : l'extension survit à l'app. La surveillance, elle, s'arrête.")
        }
    }

    private func open(_ page: MainPage) {
        model.mainPage = page
        openWindow(id: "main")
    }
}

/// Ligne de commande façon menu : surlignée au survol, raccourci à droite.
private struct MenuRow: View {
    let title: LocalizedStringKey
    let shortcut: String
    let action: () -> Void
    @State private var hovered = false

    init(_ title: LocalizedStringKey, shortcut: String, action: @escaping () -> Void) {
        self.title = title
        self.shortcut = shortcut
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack {
                Text(title)
                Spacer()
                Text(verbatim: shortcut).foregroundStyle(hovered ? .white.opacity(0.8) : Theme.secondary)
            }
            .padding(.horizontal, 10).padding(.vertical, 4)
            .foregroundStyle(hovered ? .white : Theme.text)
            .background(hovered ? Color.accentColor : .clear, in: RoundedRectangle(cornerRadius: 5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 5)
        .onHover { hovered = $0 }
    }
}

// MARK: - Tunnel et mode Voyage (§5.3)

private struct TunnelBlock: View {
    @Environment(AppModel.self) private var model
    let state: UIState

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle(isOn: Binding(get: { state.tunnel != .off }, set: { model.setTunnel($0) })) {
                // Toute la largeur au libellé : l'interrupteur reste calé à droite, quelle que soit
                // la longueur de la ligne du dessous (le délai en ms changeait sa position).
                VStack(alignment: .leading, spacing: 1) {
                    Text("Tunnel sécurisé")
                    subline
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch).controlSize(.small)
            .disabled(model.tunnel.manager == nil)

            Toggle(isOn: Binding(get: { model.tunnel.voyageWanted }, set: { model.setVoyage($0) })) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(PlainText.voyageTitle)
                    Text(model.voyagePhase == .off ? String(localized: "Tout le trafic par le relais") : VoyageText.line(model.voyagePhase).text)
                        .font(.caption).foregroundStyle(Theme.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch).controlSize(.small)
            .disabled(model.tunnel.manager == nil)

            // Sortie du mode : seulement si le profil la permet, mode demandé.
            if model.homeExitAvailable, model.tunnel.voyageWanted {
                VStack(alignment: .leading, spacing: 4) {
                    Picker("Sortie", selection: Binding(get: { model.tunnel.voyageExit }, set: { model.setVoyageExit($0) })) {
                        ForEach(VoyageExit.allCases, id: \.self) { exit in
                            Text(exit == .home ? model.homeName : VoyageText.exitLabel(exit)).tag(exit)
                        }
                    }
                    .pickerStyle(.segmented).controlSize(.small)
                    SmallLine(model.voyageExitLine).font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .menuPadding()
    }

    /// « muet depuis n s » avance seul : la ligne se relit chaque seconde quand le tunnel est en panne.
    @ViewBuilder private var subline: some View {
        if state.headline == .degraded, model.surveillance.waitingForNetwork {
            // Aucune connexion nulle part : ce n'est pas le tunnel, ton neutre.
            Text(TunnelSurveillance.noNetworkHint).font(.caption).foregroundStyle(Theme.secondary)
        } else if state.headline == .degraded {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                Text(model.mutedSeconds.map { String(localized: "Ne répond plus depuis \($0) s") } ?? String(localized: "Ne répond plus"))
                    .font(.caption).foregroundStyle(Theme.red)
            }
        } else {
            Text(detail).font(.caption).monospacedDigit().foregroundStyle(Theme.secondary)
        }
    }

    private var detail: String {
        switch state.tunnel {
        case .off: return String(localized: "Coupé · le trafic passe en direct")
        case .connecting: return String(localized: "Connexion à \(model.hubName)…")
        case .up: return model.hubName + (state.rttMs.map { " · \(Int($0.rounded())) ms" } ?? "")
        }
    }
}

// MARK: - Connexion (§5.4)

private struct ConnectionsBlock: View {
    @Environment(AppModel.self) private var model
    let state: UIState

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            BlockTitle("Connexion").padding(.horizontal, 10).padding(.bottom, 2)
            ForEach(state.rows.filter { $0.info.kind != .other || $0.info.isUsable }) { row in
                let clickable = MenuText.canSwitch(to: row, in: state)
                Button {
                    Task { await model.switchTunnel(to: row.info.index) }
                } label: {
                    ConnectionMenuRow(row: row, state: state)
                }
                .buttonStyle(.plain)
                .disabled(!clickable)
                .help(clickable ? "Faire passer le tunnel par \(row.info.displayName), sans coupure" : "")
                .accessibilityLabel(MenuText.accessibility(row))
                .accessibilityHint(clickable ? "Fait passer le tunnel par cette connexion" : "")
            }
        }
        .padding(.horizontal, 5).padding(.vertical, 6)
    }
}

private struct ConnectionMenuRow: View {
    @Environment(AppModel.self) private var model
    let row: UIState.Row
    let state: UIState
    @State private var hovered = false

    var body: some View {
        let selected = row.isCarrier || (state.tunnel != .up && row.isDirect)
        HStack(spacing: 8) {
            Image(systemName: "checkmark").opacity(selected ? 1 : 0).frame(width: 12).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(row.info.displayName).lineLimit(1)
                if let line = progress {
                    SmallLine(line).font(.caption)
                }
            }
            Spacer()
            if row.info.isUsable {
                QualityMeter(quality: Quality.of(row), height: 11)
            } else {
                Text("absente").font(.caption).foregroundStyle(Theme.secondary)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 4)
        .foregroundStyle(row.info.isUsable ? Theme.text : Theme.inactive)
        .background(hovered && MenuText.canSwitch(to: row, in: state) ? Color.primary.opacity(0.08) : .clear,
                    in: RoundedRectangle(cornerRadius: 5))
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
    }

    /// Pendant un changement, la cible nomme l'étape ; le résultat reste 3 s.
    private var progress: LineText? {
        if row.isSwitchTarget, let phase = state.switchPhase {
            return PlainText.switchStep(phase, previousName: state.carrier?.displayName)
        }
        if let result = model.switchResult, result.target == row.info.index { return result.line }
        return nil
    }
}

// MARK: - En cas de panne (§5.5)

private struct ModeBlock: View {
    @Environment(AppModel.self) private var model
    let state: UIState

    var body: some View {
        @Bindable var surveillance = model.surveillance
        VStack(alignment: .leading, spacing: 6) {
            BlockTitle("En cas de panne")
            Picker("En cas de panne", selection: $surveillance.mode) {
                ForEach(PlainText.modes, id: \.self) { Text(PlainText.modeLabel($0)).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden()
            HStack(spacing: 4) {
                Text("Accès à la maison :").foregroundStyle(Theme.secondary)
                Text(PlainText.routeTitle(tunnel: state.tunnel, routing: model.routing, splitOn: model.tunnel.splitRoutes).lowercased())
            }
            .font(.caption)
        }
        .menuPadding()
    }
}

// MARK: - Ligne d'état (§5.6)

private struct StatusLine: View {
    @Environment(AppModel.self) private var model
    let state: UIState

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(text).font(.caption).foregroundStyle(Theme.secondary)
                .fixedSize(horizontal: false, vertical: true)
            // En panne en mode Manuel ou Fixe : rien ne changera seul, on propose le secours.
            if state.headline == .degraded, model.surveillance.mode != .follow, let fallback = model.firstFallback {
                Button("Passer sur \(fallback.displayName)") {
                    Task { await model.switchTunnel(to: fallback.index) }
                }
                .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .menuPadding()
    }

    private var text: String {
        // Sans configuration enregistrée, l'interrupteur est inerte — le dire.
        // (macOS efface la configuration VPN d'une app quand on supprime cette app.)
        if model.tunnel.manager == nil {
            return String(localized: "Aucune configuration du tunnel : Réglages… › Tunnel › « Importer un fichier… », puis « Enregistrer ».")
        }
        if model.directConfirm != nil { return DirectText.neverAlone }
        switch state.tunnel {
        case .off: return String(localized: "Tunnel coupé à la main.")
        case .connecting: return String(localized: "Connexion au relais…")
        case .up:
            if state.switchPhase != nil { return String(localized: "Changement de connexion : vérification, puis bascule en moins de 2 s.") }
            if state.headline == .degraded, !model.surveillance.lastEventShown.isEmpty { return model.surveillance.lastEventShown }
            guard let report = model.tunnel.lastSwitch, let at = model.tunnel.lastSwitchAt else { return String(localized: "Aucun changement de connexion depuis le lancement.") }
            // Heure au format de la langue (I7).
            return MenuText.lastSwitch(report, at: at.formatted(date: .omitted, time: .shortened),
                                       fromName: model.interfaceName(report.previous), toName: model.interfaceName(report.target))
        }
    }
}

// MARK: - Briques

/// Titre de section du menu (et du confirmateur du trafic direct).
struct BlockTitle: View {
    let text: Text
    init(_ text: LocalizedStringKey) { self.text = Text(text) }
    @_disfavoredOverload
    init<S: StringProtocol>(_ text: S) { self.text = Text(text) }

    var body: some View {
        text.font(.caption.weight(.semibold)).foregroundStyle(Theme.secondary)
    }
}

private extension View {
    func menuPadding() -> some View {
        padding(.horizontal, 15).padding(.vertical, 8)
    }
}
