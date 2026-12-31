// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — événements typés (consigne d'interface du 30/11, §3, §6.2, étape 4).
// Le journal texte du spike ne suffit pas à l'Aperçu, au Journal filtrable ni, plus tard, à la frise
// des statistiques : chaque fait marquant devient une valeur (type, gravité, texte), conservée.
// La gravité se lit au GLYPHE d'abord (◉ ◎ ✕), la couleur vient en second (§7).

import Foundation

public struct AppEvent: Sendable, Equatable, Codable, Identifiable {
    public enum Kind: String, Sendable, Codable, CaseIterable {
        case switching, outage, route, tunnel

        public var label: String {
            switch self {
            case .switching: return "Bascule"
            case .outage: return "Panne"
            case .route: return "Route"
            case .tunnel: return "Tunnel"
            }
        }
    }

    public enum Severity: String, Sendable, Codable {
        /// Réussite.
        case good
        /// Réaction ou changement (relance, repli, changement de route).
        case warning
        /// Échec ou retour arrière.
        case bad

        public var glyph: String {
            switch self {
            case .good: return "◉"
            case .warning: return "◎"
            case .bad: return "✕"
            }
        }

        /// Mot stable de l'export CSV (format de données, non traduit).
        public var label: String {
            switch self {
            case .good: return "réussite"
            case .warning: return "réaction"
            case .bad: return "échec"
            }
        }

        /// Le même mot, dans la langue de l'interface (VoiceOver).
        public var spokenLabel: String {
            switch self {
            case .good: return tr("réussite")
            case .warning: return tr("réaction")
            case .bad: return tr("échec")
            }
        }

        public var tone: Headline.Tone {
            switch self {
            case .good: return .good
            case .warning: return .warning
            case .bad: return .bad
            }
        }
    }

    public var id: UUID
    public var date: Date
    public var kind: Kind
    public var severity: Severity
    public var text: String
    /// Ce que l'événement EST, pour les statistiques (croquis du 06/12, E1) : la frise et la table
    /// ne relisent pas le texte, qui peut être reformulé. Absent des événements d'avant le 06/12.
    public var detail: Detail?

    public struct Detail: Sendable, Equatable, Codable {
        /// Valeur brute d'une `Nature` ; une valeur inconnue (version plus récente) reste lisible.
        public var nature: String
        /// Noms affichés des services réseau de départ et d'arrivée, quand ils ont un sens.
        public var from: String?
        public var to: String?

        public init(_ nature: Nature, from: String? = nil, to: String? = nil) {
            self.nature = nature.rawValue
            self.from = from
            self.to = to
        }
    }

    public enum Nature: String, Sendable, CaseIterable {
        /// Le tunnel est passé sur `to` (clic, repli ou retour automatique).
        case switched
        /// Une bascule vers `to` n'a pas abouti (refus, épinglage refusé, retour arrière).
        case switchFailed
        /// Relance sur place réussie.
        case rebound
        /// Panne constatée (échos perdus, ou interface porteuse `from` disparue).
        case outage
        case routeHub, routeDirect
        case tunnelUp, tunnelDown
    }

    public var nature: Nature? { detail.flatMap { Nature(rawValue: $0.nature) } }

    public init(id: UUID = UUID(), date: Date, kind: Kind, severity: Severity, text: String, detail: Detail? = nil) {
        self.id = id
        self.date = date
        self.kind = kind
        self.severity = severity
        self.text = text
        self.detail = detail
    }

    // MARK: - Fabriques

    /// Bascule gardée lancée à la main (menu, Aperçu, banc d'essai).
    public static func switched(_ report: SwitchReport, fromName: String?, toName: String?, at date: Date) -> AppEvent {
        let to = toName ?? tr("l'interface \(report.target)")
        let from = fromName ?? tr("la précédente")
        let failed = Detail(.switchFailed, from: fromName, to: toName)
        switch report.outcome {
        case .committed:
            let delay = report.verifyMs.map { tr(" · trafic revenu en \(Int($0.rounded())) ms") } ?? ""
            return AppEvent(date: date, kind: .switching, severity: .good, text: tr("Bascule \(from) → \(to)\(delay)"),
                            detail: Detail(.switched, from: fromName, to: toName))
        case .refused:
            return AppEvent(date: date, kind: .switching, severity: .bad,
                            text: tr("Bascule vers \(to) refusée au pré-vol · \(MenuText.shortRefusal(report.reason))"), detail: failed)
        case .pinFailed:
            return AppEvent(date: date, kind: .switching, severity: .bad, text: tr("Bascule vers \(to) : épinglage refusé par l'extension"), detail: failed)
        case .rolledBack:
            return AppEvent(date: date, kind: .switching, severity: .bad, text: tr("Bascule vers \(to) annulée · retour sur \(from)"), detail: failed)
        case .degraded:
            return AppEvent(date: date, kind: .switching, severity: .bad, text: tr("Bascule vers \(to) ratée · tunnel dégradé"), detail: failed)
        }
    }

    /// Événement de la surveillance. Un écho perdu isolé, compté ou excusé, n'est pas un fait marquant.
    public static func monitored(_ event: MonitorEvent, interfaceName: (UInt32) -> String?, at date: Date) -> AppEvent? {
        switch event {
        case .miss, .excused, .interfaceBack, .portal, .waiting:
            return nil
        case .down(let misses):
            return AppEvent(date: date, kind: .outage, severity: .bad, text: tr("Panne du tunnel après \(misses) échos perdus"),
                            detail: Detail(.outage))
        case .rebound(let ok, let verifyMs, let reason):
            if ok {
                let delay = verifyMs.map { tr(" · trafic revenu en \(Int($0.rounded())) ms") } ?? ""
                return AppEvent(date: date, kind: .outage, severity: .warning, text: tr("Relance sur un nouveau port\(delay)"),
                                detail: Detail(.rebound))
            }
            return AppEvent(date: date, kind: .outage, severity: .bad, text: tr("Relance sans effet · \(reason)"))
        case .switched(let target, let outcome):
            let name = interfaceName(target) ?? tr("l'interface \(target)")
            if outcome == .committed {
                return AppEvent(date: date, kind: .outage, severity: .warning, text: tr("Repli automatique sur \(name)"),
                                detail: Detail(.switched, to: interfaceName(target)))
            }
            return AppEvent(date: date, kind: .outage, severity: .bad, text: tr("Repli sur \(name) raté (\(outcome.rawValue))"),
                            detail: Detail(.switchFailed, to: interfaceName(target)))
        case .degraded(let reason):
            return AppEvent(date: date, kind: .outage, severity: .bad, text: tr("Tunnel dégradé · \(reason)"))
        case .recovered(let how, let interface):
            // Après un repli, le nom du lien et non son numéro (défaut D5 du 08/12).
            let cause = interface.map { tr("repli sur \(interfaceName($0) ?? tr("l'interface \($0)"))") } ?? how
            return AppEvent(date: date, kind: .outage, severity: .good, text: tr("Tunnel rétabli · \(cause)"))
        case .carrierLost(let interface):
            let name = interfaceName(interface) ?? tr("l'interface \(interface)")
            return AppEvent(date: date, kind: .outage, severity: .bad, text: tr("\(name) a disparu · repli sans relance"),
                            detail: Detail(.outage, from: interfaceName(interface)))
        case .returned(let target, let outcome):
            let name = interfaceName(target) ?? tr("l'interface \(target)")
            if outcome == .committed {
                return AppEvent(date: date, kind: .switching, severity: .good, text: tr("Retour automatique sur \(name)"),
                                detail: Detail(.switched, to: interfaceName(target)))
            }
            return AppEvent(date: date, kind: .switching, severity: .warning, text: tr("Retour sur \(name) raté (\(outcome.rawValue))"),
                            detail: Detail(.switchFailed, to: interfaceName(target)))
        }
    }

    /// Changement des routes du split (retrait ou annonce), avec la raison de l'extension.
    public static func routeChanged(splitOn: Bool, reason: String?, at date: Date) -> AppEvent {
        let detail = MenuText.cleaned(reason).map { " · \($0)" } ?? ""
        return AppEvent(date: date, kind: .route, severity: .warning,
                        text: (splitOn ? tr("Routes par le hub") : tr("Routes en direct")) + detail,
                        detail: Detail(splitOn ? .routeHub : .routeDirect))
    }

    public static func tunnelChanged(up: Bool, via: String?, at date: Date) -> AppEvent {
        up ? AppEvent(date: date, kind: .tunnel, severity: .good, text: tr("Tunnel monté") + (via.map { tr(" · via \($0)") } ?? ""),
                      detail: Detail(.tunnelUp, to: via))
           : AppEvent(date: date, kind: .tunnel, severity: .warning, text: tr("Tunnel coupé"), detail: Detail(.tunnelDown))
    }

    // MARK: - Export

    public static let csvHeader = "ts_utc,type,gravite,texte"

    /// Export CSV : horodatage UTC (ISO 8601, convention du CDC §10.2), une ligne par événement.
    public static func csv(_ events: [AppEvent]) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let lines = events.map { event in
            [formatter.string(from: event.date), event.kind.label.lowercased(), event.severity.label, escape(event.text)].joined(separator: ",")
        }
        return ([csvHeader] + lines).joined(separator: "\n") + "\n"
    }

    static func escape(_ value: String) -> String {
        guard value.contains(where: { $0 == "," || $0 == "\"" || $0.isNewline }) else { return value }
        return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}
