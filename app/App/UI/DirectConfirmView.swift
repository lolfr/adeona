// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — ligne « Trafic direct » du menu et son confirmateur (consigne du 30/11, §5.7 ;
// cadrage du 01/12, lot 3). Le geste change l'adresse externe du Mac : il ne part jamais seul, et
// le confirmateur nomme les deux régimes (tunnel sans coupure ; trafic direct pour les NOUVELLES
// connexions, les anciennes restant sur l'ancien lien tant qu'il est branché — mesuré le 30/11).
// Textes et règles : AdeonaCore (`DirectText`, testé).

import AdeonaCore
import SwiftUI

/// « TRAFIC DIRECT · Wi-Fi                    [ Changer… ] »
struct DirectLine: View {
    @Environment(AppModel.self) private var model
    let state: UIState

    var body: some View {
        HStack {
            BlockTitle(DirectText.menuTitle(directName: state.direct?.displayName))
            Spacer()
            Button("Changer…") { model.openDirectConfirm() }
                .font(Theme.font(Theme.small))
                .disabled(model.directCandidates.isEmpty)
                .help(model.directCandidates.isEmpty
                      ? "Aucune autre interface utilisable pour le trafic direct."
                      : "Choisir l'interface du trafic direct : les nouvelles connexions y passeront.")
        }
        .padding(.horizontal, 14).padding(.bottom, 10)
    }
}

/// Remplace les blocs Interfaces et Bascule le temps de la confirmation.
struct DirectConfirmView: View {
    @Environment(AppModel.self) private var model
    let state: UIState

    var body: some View {
        let confirm = model.directConfirm ?? AppModel.DirectConfirm(targetIndex: nil, moveTunnel: false)
        let candidates = model.directCandidates
        let target = candidates.first { $0.info.index == confirm.targetIndex }?.info

        VStack(alignment: .leading, spacing: 8) {
            HStack {
                BlockTitle("Trafic direct")
                Spacer()
                Text("aujourd'hui sur \(state.direct?.displayName ?? String(localized: "aucune interface"))")
                    .font(Theme.font(Theme.small)).foregroundStyle(Theme.secondary)
            }
            Text("Passer le trafic direct sur")

            // Choix de la cible : une liste à choix unique, la forme (◉ / ○) porte la sélection.
            ForEach(candidates) { row in
                Button {
                    model.directConfirm?.targetIndex = row.info.index
                } label: {
                    HStack {
                        Text(verbatim: row.info.index == confirm.targetIndex ? "◉" : "○").accessibilityHidden(true)
                        Text(row.info.displayName).lineLimit(1)
                        Spacer()
                        Text(MenuText.scoreAndRtt(row.metrics)).font(Theme.font(Theme.small)).foregroundStyle(Theme.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(confirm.isRunning || confirm.result != nil)
                .accessibilityLabel(row.info.displayName)
                .accessibilityAddTraits(row.info.index == confirm.targetIndex ? .isSelected : [])
            }

            if let target {
                let choice = DirectText.tunnelChoice(tunnel: state.tunnel, carrier: state.carrier, target: target, checked: confirm.moveTunnel)
                Toggle(isOn: Binding(get: { confirm.moveTunnel && choice.enabled }, set: { model.directConfirm?.moveTunnel = $0 })) {
                    Text(choice.text).font(Theme.font(Theme.small))
                }
                .toggleStyle(.checkbox)
                .disabled(!choice.enabled || confirm.isRunning || confirm.result != nil)

                HStack(spacing: 8) {
                    Text(verbatim: "■").accessibilityHidden(true)   // toujours appliqué : ce n'est pas une case
                    Text(DirectText.directLine(from: state.direct, to: target)).font(Theme.font(Theme.small))
                }

                if let phase = confirm.phase {
                    // Pendant l'exécution, les étapes remplacent l'avertissement.
                    ForEach(DirectText.steps(phase: phase, targetName: target.displayName, tunnelMoves: confirm.tunnelMoves), id: \.text) { step in
                        HStack(spacing: 8) {
                            Text(step.mark.rawValue).frame(width: 14)
                            Text(step.text)
                        }
                        .font(Theme.font(Theme.small))
                        .foregroundStyle(step.mark == .failed ? Theme.red : (step.mark == .waiting ? Theme.secondary : Theme.text))
                    }
                } else if let result = confirm.result {
                    SmallLine(result)
                } else {
                    Text(DirectText.baseWarning(from: state.direct, to: target))
                        .font(Theme.font(Theme.small)).foregroundStyle(Theme.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    ForEach(DirectText.extraWarnings(target: target, leavesHome: model.leavesHome(target: target)), id: \.self) { warning in
                        Text(warning)
                            .font(Theme.font(Theme.small)).foregroundStyle(Theme.amber)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            HStack {
                Spacer()
                Button("Annuler") { model.cancelDirectConfirm() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(confirm.isRunning)
                // Pas de raccourci « Entrée » : un geste qui change l'adresse externe du Mac demande un clic.
                Button("Basculer le trafic direct") { Task { await model.runDirectSwitch() } }
                    .disabled(target == nil || confirm.isRunning || confirm.result != nil)
            }
            .font(Theme.font(Theme.small))
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }
}
