// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — libellés et règles du menu (consigne d'interface du 30/11, §5).
// Fonctions pures : le choix d'un texte et de son ton ne dépend d'aucune vue, et se teste.
// Le ton ne porte jamais seul une information (§7) : chaque texte se suffit.

import Foundation

/// Routage par le hub, vu par l'interface (reflet du `RouteMode` de l'extension).
public enum HubRouting: Sendable, Equatable, CaseIterable {
    case automatic, always, never

    public var label: String {
        switch self {
        case .automatic: return tr("Automatique")
        case .always: return tr("Toujours")
        case .never: return tr("Jamais")
        }
    }
}

/// Un texte et son ton (la couleur vient en second).
public struct LineText: Sendable, Equatable {
    public var text: String
    public var tone: Headline.Tone

    public init(_ text: String, _ tone: Headline.Tone = .neutral) {
        self.text = text
        self.tone = tone
    }
}

public enum MenuText {

    // MARK: - Bloc Tunnel (§5.3)

    /// Sous-ligne du tunnel. `mutedSeconds` : temps depuis le dernier écho reçu, si connu.
    public static func tunnelSubline(_ state: UIState, mutedSeconds: Int? = nil) -> LineText {
        switch state.tunnel {
        case .off:
            return LineText(tr("coupé · le trafic direct continue"))
        case .connecting:
            return LineText(tr("connexion…"))
        case .up:
            let via = state.carrier.map { tr("via \($0.displayName)") } ?? tr("non épinglé · route par défaut")
            if state.headline == .degraded {
                return LineText(mutedSeconds.map { tr("\(via) · muet depuis \($0) s") } ?? tr("\(via) · muet"), .bad)
            }
            return LineText(state.rttMs.map { tr("\(via) · \(Int($0.rounded())) ms") } ?? via)
        }
    }

    /// Ligne de raison sous le sélecteur « ROUTES PAR LE HUB ».
    /// `splitOn` : préfixes du split annoncés (par le hub) ou retirés (en direct), `nil` si inconnu.
    /// `reason` : la raison donnée par l'extension, reprise telle quelle.
    public static func routeReason(tunnel: TunnelPhase, routing: HubRouting, splitOn: Bool?, reason: String?) -> LineText {
        guard tunnel == .up else { return LineText(tr("Tunnel coupé : rien ne passe par le hub.")) }
        switch routing {
        case .always:
            return LineText(tr("Par le hub · forcé, même à la maison"))
        case .never:
            // L'extension ne dit pas si la maison est reconnue en mode forcé : pas d'avertissement
            // « hors de la maison » tant qu'elle ne l'expose pas (consigne §9.1).
            return LineText(tr("En direct · forcé"))
        case .automatic:
            let detail = cleaned(reason).map { " · \($0)" } ?? ""
            switch splitOn {
            case .some(false): return LineText(tr("En direct\(detail)"), .good)
            case .some(true): return LineText(tr("Par le hub\(detail)"))
            case .none: return LineText(tr("État des routes inconnu"))
            }
        }
    }

    /// Retire les préfixes techniques que l'extension met devant sa raison.
    static func cleaned(_ reason: String?) -> String? {
        guard var text = reason?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return nil }
        for prefix in ["mode automatique : ", "démarrage : "] where text.hasPrefix(prefix) {
            text.removeFirst(prefix.count)
        }
        return text.isEmpty ? nil : text
    }

    // MARK: - Interfaces (§5.4)

    /// Une ligne d'interface lance-t-elle une bascule ? Tunnel monté, interface utilisable, pas
    /// déjà porteuse, aucune bascule en cours.
    public static func canSwitch(to row: UIState.Row, in state: UIState) -> Bool {
        state.tunnel == .up && row.info.isUsable && !row.isCarrier && state.switchPhase == nil
    }

    /// Seconde ligne de la cible pendant la bascule : les étapes sont nommées.
    public static func switchProgress(_ phase: SwitchPhase, previousName: String?) -> LineText {
        switch phase {
        case .preflight: return LineText(tr("pré-vol …"), .warning)
        case .pin: return LineText(tr("pré-vol ✓ · bascule …"), .warning)
        case .verify: return LineText(tr("pré-vol ✓ · bascule ✓ · vérification …"), .warning)
        case .rollback: return LineText(tr("vérification ✕ · retour sur \(previousName ?? tr("la précédente")) …"), .bad)
        }
    }

    /// Seconde ligne de la cible une fois la bascule finie (affichée 3 s).
    public static func switchResult(_ report: SwitchReport, previousName: String?) -> LineText {
        switch report.outcome {
        case .committed:
            return LineText(report.verifyMs.map { tr("ok · trafic revenu en \(Int($0.rounded())) ms") } ?? tr("ok · trafic revenu"), .good)
        case .refused:
            return LineText(tr("refusée au pré-vol · \(shortRefusal(report.reason))"), .bad)
        case .pinFailed:
            return LineText(tr("épinglage refusé par l'extension"), .bad)
        case .rolledBack:
            return LineText(tr("retour arrière · \(previousName ?? tr("la précédente")) conservée"), .bad)
        case .degraded:
            return LineText(tr("bascule ratée · tunnel dégradé"), .bad)
        }
    }

    /// Raison courte d'un refus au pré-vol, tirée de la raison longue du journal.
    static func shortRefusal(_ reason: String) -> String {
        if reason.contains("pas de route") { return tr("pas de route") }
        if reason.contains("sans réponse") { return tr("aucune réponse") }
        if reason.contains("contrôle de route impossible") { return tr("contrôle impossible") }
        return tr("voir le journal")
    }

    // MARK: - Mode de bascule (§5.5)

    public static func modeLabel(_ mode: MonitorMode) -> String {
        switch mode {
        case .manual: return tr("Manuel")
        case .follow: return tr("Suivi")
        case .locked: return tr("Verrouillé")
        }
    }

    /// Ligne d'aide sous le sélecteur. Avant F1, « Suivi » nomme l'ordre de repli réel.
    public static func modeHelp(_ mode: MonitorMode, order: FallbackOrder = .standard) -> String {
        switch mode {
        case .manual: return tr("Tu choisis. Panne : relance sur place.")
        case .follow: return tr("En panne, bascule seule : \(order.kinds.map(\.label).joined(separator: ", ")).")
        case .locked: return tr("Interface imposée, aucune bascule auto.")
        }
    }

    // MARK: - Ligne d'état (§5.6)

    /// Résumé de la dernière bascule : « Dernier changement 14:02 · Wi-Fi → Ethernet · 34 ms ».
    public static func lastSwitch(_ report: SwitchReport, at time: String, fromName: String?, toName: String?) -> String {
        let result: String
        switch report.outcome {
        case .committed: result = report.verifyMs.map { tr("\(Int($0.rounded())) ms") } ?? tr("ok")
        case .refused: result = tr("refusée")
        case .pinFailed: result = tr("épinglage refusé")
        case .rolledBack: result = tr("retour arrière")
        case .degraded: result = tr("ratée")
        }
        return tr("Dernier changement \(time) · \(fromName ?? "?") → \(toName ?? "?") · \(result)")
    }

    public static var switchingStatus: String { tr("Bascule gardée : pré-vol, épinglage, vérification sous 2 s.") }
    public static var tunnelOffStatus: String { tr("Tunnel coupé à la main.") }
    public static var noSwitchYet: String { tr("Aucune bascule depuis le lancement.") }

    // MARK: - Score des interfaces (F1)

    /// Ce que le score dit, et ce qu'il ne dit pas (cadrage F1, T1 et T2).
    public static var scoreHelp: String { tr("Score : qualité du chemin vers le hub par cette interface (latence et perte sur 10 minutes). Il ne mesure pas le débit.") }

    /// Colonne « score · RTT » d'une ligne d'interface : « 94 · 4 ms », « — » sans mesure.
    public static func scoreAndRtt(_ metrics: InterfaceMetrics?) -> String {
        guard let metrics else { return "—" }
        let rtt = metrics.rttMs.map { tr("\(Int($0.rounded())) ms") }
        switch (metrics.score, rtt) {
        case (let score?, let rtt?): return "\(score) · \(rtt)"
        case (let score?, nil): return tr("\(score) · sans réponse")
        case (nil, let rtt?): return "… · \(rtt)"      // trop peu de tours pour un score
        case (nil, nil): return tr("… · sans réponse")
        }
    }

    public static func loss(_ metrics: InterfaceMetrics?) -> String {
        guard let loss = metrics?.lossPct else { return "—" }
        return loss == loss.rounded() ? "\(Int(loss)) %" : PlainText.decimal(loss, digits: 1) + " %"
    }

    // MARK: - Démarrage du tunnel (§5.3)

    /// Interface sur laquelle monter le tunnel : la dernière porteuse si elle est utilisable, sinon
    /// la première utilisable de l'ordre de repli ; `nil` s'il n'y en a aucune (non épinglé).
    public static func startupInterface(lastCarrierName: String?, interfaces: [InterfaceInfo], order: FallbackOrder) -> InterfaceInfo? {
        if let name = lastCarrierName, let last = interfaces.first(where: { $0.name == name }), last.isUsable {
            return last
        }
        return order.sorted(interfaces).first(where: \.isUsable)
    }

    // MARK: - VoiceOver (§7)

    public static func accessibility(_ row: UIState.Row) -> String {
        // « nom, score, RTT », puis l'état (consigne §7).
        let status = row.isCarrier ? tr("porte le tunnel") : (row.info.isUsable ? tr("prête") : tr("inactive"))
        var parts = [row.info.displayName]
        if let score = row.score { parts.append(tr("score \(score)")) }
        if let rtt = row.metrics?.rttMs { parts.append(tr("\(Int(rtt.rounded())) millisecondes")) }
        parts.append(status)
        return parts.joined(separator: ", ")
    }
}
