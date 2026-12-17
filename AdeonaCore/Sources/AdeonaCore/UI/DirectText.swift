// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — textes et règles du confirmateur « Trafic direct » (consigne d'interface du 30/11,
// §5.7 ; cadrage du 01/12, lot 3).
// Le confirmateur nomme les deux régimes et leurs conséquences. Fonctions pures, testées.
//
// 🚨 Corrigé le 30/11 au soir : changer l'ordre des services NE COUPE PAS les sessions ouvertes tant
// que l'ancien lien reste branché. Mesuré : trafic direct revenu sur le Wi-Fi, 6 connexions IPv6
// encore établies depuis l'adresse de l'iPhone, et Safari qui affichait toujours l'adresse de l'opérateur mobile.
// Seules les NOUVELLES connexions suivent la nouvelle interface. Les textes disent donc cela, et non
// « coupe les sessions » comme l'écrivaient la consigne et le CDC.

import Foundation

public enum DirectText {

    // MARK: - Ligne du menu

    /// « TRAFIC DIRECT · Wi-Fi ».
    public static func menuTitle(directName: String?) -> String {
        tr("TRAFIC DIRECT · \(directName ?? tr("aucune interface"))")
    }

    public static var neverAlone: String { tr("Le trafic direct ne bascule jamais seul.") }

    // MARK: - Case « Tunnel »

    public struct TunnelChoice: Sendable, Equatable {
        public var text: String
        /// La case peut être cochée ou décochée.
        public var enabled: Bool
        /// Le tunnel basculera effectivement dans la même opération.
        public var willMove: Bool
    }

    /// La case est cochée par défaut, sauf en mode Verrouillé (interface imposée).
    public static func tunnelCheckedByDefault(mode: MonitorMode) -> Bool {
        mode != .locked
    }

    /// Ligne « Tunnel » du confirmateur. `carrier` : interface qui porte le tunnel (`nil` s'il est
    /// coupé ou non épinglé) ; `checked` : l'état de la case.
    public static func tunnelChoice(tunnel: TunnelPhase, carrier: InterfaceInfo?, target: InterfaceInfo, checked: Bool) -> TunnelChoice {
        guard tunnel == .up else {
            return TunnelChoice(text: tr("Tunnel · coupé, non concerné"), enabled: false, willMove: false)
        }
        if let carrier, carrier.index == target.index {
            return TunnelChoice(text: tr("Tunnel · déjà sur \(target.displayName)"), enabled: false, willMove: false)
        }
        let from = carrier?.displayName ?? tr("route par défaut")
        if checked {
            return TunnelChoice(text: tr("Tunnel · \(from) → \(target.displayName) · sans coupure"), enabled: true, willMove: true)
        }
        return TunnelChoice(text: tr("Tunnel · reste sur \(from)"), enabled: true, willMove: false)
    }

    /// Ligne « Trafic direct », toujours appliquée.
    public static func directLine(from current: InterfaceInfo?, to target: InterfaceInfo) -> String {
        tr("Trafic direct · \(current?.displayName ?? "?") → \(target.displayName) · nouvelles connexions")
    }

    // MARK: - Avertissements

    /// Ce qui se passe vraiment (mesuré le 30/11) : les nouvelles connexions suivent, les anciennes restent.
    public static func baseWarning(from current: InterfaceInfo?, to target: InterfaceInfo) -> String {
        let origin = current?.displayName ?? tr("l'ancien lien")
        return tr("Les nouvelles connexions passeront par \(target.displayName). Celles déjà ouvertes restent sur \(origin) tant qu'il est branché : un téléchargement en cours y continue. macOS demande ton autorisation la première fois.")
    }

    /// Avertissements supplémentaires (cadrage, T5). `leavesHome` : le trafic direct quitte le réseau
    /// de la maison, donc ses résolveurs DNS.
    public static func extraWarnings(target: InterfaceInfo, leavesHome: Bool) -> [String] {
        var warnings: [String] = []
        if target.kind == .iphone {
            warnings.append(tr("Tout le trafic du Mac passera par l'iPhone : sauvegardes, iCloud et mises à jour comptent sur le forfait."))
        }
        if target.kind == .mobileRouter {
            warnings.append(tr("Tout le trafic du Mac passera par le routeur mobile : sauvegardes, iCloud et mises à jour comptent sur son forfait."))
        }
        if leavesHome {
            warnings.append(tr("Les noms de la maison ne se résoudront plus par le Pi-hole, et son filtrage ne s'appliquera plus."))
        }
        return warnings
    }

    /// Le trafic direct quitte-t-il le réseau de la maison ? Oui si l'interface actuelle y a une
    /// adresse et que la cible n'en a pas.
    /// `homeSubnet` : `[Home] Subnet` du profil ; sans maison, on ne sait pas, et on ne le dit pas.
    public static func leavesHome(currentIPv4: [String], targetIPv4: [String], homeSubnet: String?) -> Bool {
        guard let homeSubnet, let home = IPPrefix(homeSubnet) else { return false }
        func inside(_ addresses: [String]) -> Bool { addresses.contains { IPPrefix($0)?.isInside(home) == true } }
        return inside(currentIPv4) && !inside(targetIPv4)
    }

    // MARK: - Étapes

    public struct Step: Sendable, Equatable {
        public enum Mark: String, Sendable, Equatable {
            case done = "✓", running = "…", waiting = "·", failed = "✕"
        }
        public var mark: Mark
        public var text: String
    }

    /// Les étapes, une par ligne, à la place de l'avertissement pendant l'exécution.
    /// `phase` : l'étape en cours ; `tunnelMoves` : le tunnel bascule dans la même opération.
    public static func steps(phase: DirectPhase, targetName: String, tunnelMoves: Bool) -> [Step] {
        var ordered: [(DirectPhase, String)] = [(.preflight, tr("pré-vol · DNS et TCP par \(targetName)"))]
        if tunnelMoves { ordered.append((.tunnel, tr("tunnel → \(targetName) · sans coupure"))) }
        ordered.append((.order, tr("ordre des services")))
        ordered.append((.verify, tr("vérification · 2 cibles, sous 20 s")))

        if phase == .rollback {
            // La vérification a échoué : tout ce qui précède est fait, puis le retour arrière.
            var steps = ordered.map { Step(mark: $0.0 == .verify ? .failed : .done, text: $0.1) }
            steps.append(Step(mark: .running, text: tr("retour arrière")))
            return steps
        }
        let current = ordered.firstIndex { $0.0 == phase } ?? 0
        return ordered.enumerated().map { index, step in
            Step(mark: index < current ? .done : (index == current ? .running : .waiting), text: step.1)
        }
    }

    // MARK: - Résultat

    public static func result(_ report: DirectReport, targetName: String, originName: String?) -> LineText {
        let origin = originName ?? tr("l'ordre précédent")
        switch report.outcome {
        case .committed:
            return LineText(tr("ok · trafic direct sur \(targetName)"), .good)
        case .refused:
            return LineText(tr("refusé au pré-vol · \(targetName) ne joint pas Internet"), .bad)
        case .tunnelRefused:
            return LineText(tr("le tunnel n'a pas basculé · rien n'a changé"), .bad)
        case .orderFailed:
            return LineText(tr("ordre des services non écrit · \(shortOrderFailure(report.reason))"), .bad)
        case .rolledBack:
            return LineText(tr("retour arrière · \(origin) conservé"), .bad)
        case .stuck:
            return LineText(tr("retour arrière impossible · l'ordre sera restauré au prochain lancement"), .bad)
        }
    }

    static func shortOrderFailure(_ reason: String) -> String {
        if reason.contains("autorisation refusée") { return tr("autorisation refusée") }
        if reason.contains("introuvable") { return tr("service réseau introuvable") }
        return tr("voir le journal")
    }
}

extension AppEvent {
    /// Bascule du trafic direct, pour le Journal.
    public static func directSwitched(_ report: DirectReport, targetName: String, originName: String?, at date: Date) -> AppEvent {
        let origin = originName ?? "?"
        switch report.outcome {
        case .committed:
            let delay = report.verifyMs.map { tr(" · vérifié en \(Int($0.rounded())) ms") } ?? ""
            let tunnel = report.tunnelMoved ? tr(" · tunnel compris") : ""
            return AppEvent(date: date, kind: .switching, severity: .good, text: tr("Trafic direct \(origin) → \(targetName)\(delay)\(tunnel)"))
        case .refused:
            return AppEvent(date: date, kind: .switching, severity: .bad, text: tr("Trafic direct vers \(targetName) refusé au pré-vol"))
        case .tunnelRefused:
            return AppEvent(date: date, kind: .switching, severity: .bad, text: tr("Trafic direct vers \(targetName) abandonné · le tunnel n'a pas basculé"))
        case .orderFailed:
            return AppEvent(date: date, kind: .switching, severity: .bad,
                            text: tr("Trafic direct vers \(targetName) · ordre non écrit (\(DirectText.shortOrderFailure(report.reason)))"))
        case .rolledBack:
            return AppEvent(date: date, kind: .switching, severity: .bad, text: tr("Trafic direct vers \(targetName) annulé · retour sur \(origin)"))
        case .stuck:
            return AppEvent(date: date, kind: .switching, severity: .bad, text: tr("Trafic direct vers \(targetName) raté · retour arrière impossible"))
        }
    }
}
