// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — état dérivé de l'interface (consigne d'interface du 30/11, §3).
// L'icône, le menu et la fenêtre lisent UN état, recalculé à partir des objets du moteur par une
// fonction pure : les vues ne décident rien. Tout est testé par `swift test`, sans SwiftUI.

import Foundation

public enum TunnelPhase: Sendable, Equatable {
    case off, connecting, up
}

/// Ce que l'app relève du moteur, à plat.
public struct UIInputs: Sendable, Equatable {
    public var interfaces: [InterfaceInfo]
    public var order: FallbackOrder
    public var tunnel: TunnelPhase
    /// Interface qui porte le tunnel (0 = non épinglé ou inconnu).
    public var carrierIndex: UInt32
    /// Santé vue par la surveillance ; `nil` si elle ne tourne pas.
    public var health: MonitorHealth?
    public var switchPhase: SwitchPhase?
    public var switchTarget: UInt32?
    /// Nom BSD de l'interface principale du système (trafic direct), si connue.
    public var directName: String?
    public var rttMs: Double?
    /// Mesures par interface (score, RTT, perte), par index ; vide tant que F1 n'a rien mesuré.
    public var metrics: [UInt32: InterfaceMetrics]

    public init(interfaces: [InterfaceInfo], order: FallbackOrder = .standard, tunnel: TunnelPhase,
                carrierIndex: UInt32 = 0, health: MonitorHealth? = nil, switchPhase: SwitchPhase? = nil,
                switchTarget: UInt32? = nil, directName: String? = nil, rttMs: Double? = nil,
                metrics: [UInt32: InterfaceMetrics] = [:]) {
        self.metrics = metrics
        self.interfaces = interfaces
        self.order = order
        self.tunnel = tunnel
        self.carrierIndex = carrierIndex
        self.health = health
        self.switchPhase = switchPhase
        self.switchTarget = switchTarget
        self.directName = directName
        self.rttMs = rttMs
    }
}

/// État de l'icône : valeur pure, commune aux trois styles (Barres, Voies, Glyphes).
public struct IconState: Sendable, Equatable {
    public struct Slot: Sendable, Equatable {
        public enum Presence: Sendable, Equatable {
            case absent, ready, carrier
            /// Cible d'une bascule en cours.
            case target
        }
        public var presence: Presence
        /// `nil` tant que le score de F1 n'existe pas.
        public var score: Int?
        /// Veille, mode éco.
        public var standby: Bool

        public init(_ presence: Presence, score: Int? = nil, standby: Bool = false) {
            self.presence = presence
            self.score = score
            self.standby = standby
        }

        /// Score utilisé pour dessiner : sans mesure, une interface utilisable vaut 70 (§4.1).
        public var drawnScore: Int { score ?? (presence == .absent ? 0 : 70) }
    }

    public enum Tunnel: Sendable, Equatable {
        case off, up, degraded
    }

    /// Ordre de repli, quatre au plus.
    public var slots: [Slot]
    public var tunnel: Tunnel
    /// Aucune interface avec une adresse routable.
    public var noRoute: Bool

    public init(slots: [Slot], tunnel: Tunnel, noRoute: Bool = false) {
        self.slots = slots
        self.tunnel = tunnel
        self.noRoute = noRoute
    }
}

/// Phrase d'état de l'en-tête (§5.2). La forme d'abord (glyphe), la couleur en second (ton).
public enum Headline: Sendable, Equatable {
    case allGood, switching, recovering, degraded, connecting, off

    public enum Tone: Sendable, Equatable { case good, warning, bad, neutral }

    public var glyph: String {
        switch self {
        case .allGood: return "◉"
        case .switching, .recovering: return "◎"
        case .degraded: return "✕"
        case .connecting: return "◌"
        case .off: return "○"
        }
    }

    public var text: String {
        switch self {
        case .allGood: return tr("tout va bien")
        case .switching: return tr("bascule en cours")
        case .recovering: return tr("relance en cours")
        case .degraded: return tr("tunnel dégradé")
        case .connecting: return tr("connexion…")
        case .off: return tr("tunnel coupé")
        }
    }

    public var tone: Tone {
        switch self {
        case .allGood: return .good
        case .switching, .recovering: return .warning
        case .degraded: return .bad
        case .connecting, .off: return .neutral
        }
    }
}

public struct UIState: Sendable, Equatable {
    public struct Row: Sendable, Equatable, Identifiable {
        public var info: InterfaceInfo
        public var isCarrier: Bool
        public var isDirect: Bool
        public var isSwitchTarget: Bool
        /// Mesures de l'interface (F1) ; `nil` tant qu'elle n'a pas été sondée.
        public var metrics: InterfaceMetrics?
        /// 0–100 ; `nil` tant qu'il y a trop peu de mesures.
        public var score: Int? { metrics?.score }
        public var id: UInt32 { info.index }
    }

    /// Toutes les interfaces, dans l'ordre de repli.
    public var rows: [Row]
    public var tunnel: TunnelPhase
    public var health: MonitorHealth?
    public var switchPhase: SwitchPhase?
    public var rttMs: Double?
    public var headline: Headline
    public var icon: IconState

    public var carrier: InterfaceInfo? { rows.first(where: \.isCarrier)?.info }
    public var direct: InterfaceInfo? { rows.first(where: \.isDirect)?.info }

    /// Étiquette VoiceOver de l'icône : la phrase d'état, puis l'interface en cours (§4.1).
    public var accessibilityLabel: String {
        var label = tr("Adeona, \(headline.text)")
        if let current = carrier ?? direct { label += ", \(current.displayName)" }
        return label
    }

    /// Nombre maximal de positions dans l'icône (§4.1).
    public static let maxIconSlots = 4

    public static func derive(_ inputs: UIInputs) -> UIState {
        let ordered = inputs.order.sorted(inputs.interfaces)
        let up = inputs.tunnel == .up
        let switching = up && inputs.switchPhase != nil

        let rows = ordered.map { info in
            Row(info: info,
                isCarrier: up && inputs.carrierIndex != 0 && info.index == inputs.carrierIndex,
                isDirect: inputs.directName != nil && info.name == inputs.directName,
                isSwitchTarget: switching && info.index == inputs.switchTarget,
                // Une interface inutilisable n'a pas de mesure courante, même s'il en reste en mémoire.
                metrics: info.isUsable ? inputs.metrics[info.index] : nil)
        }

        let headline: Headline
        switch inputs.tunnel {
        case .connecting: headline = .connecting
        case .off: headline = .off
        case .up:
            if switching {
                headline = .switching
            } else if inputs.health == .recovering {
                headline = .recovering
            } else if inputs.health == .degraded {
                headline = .degraded
            } else {
                headline = .allGood   // un écho perdu isolé (« suspecte ») ne change rien (§5.2)
            }
        }

        // Icône : les liens d'accès toujours, les « autres » seulement s'ils sont utilisables.
        let shown = rows.filter { $0.info.kind != .other || $0.info.isUsable }.prefix(maxIconSlots)
        let slots = shown.map { row -> IconState.Slot in
            if row.isSwitchTarget { return IconState.Slot(.target, score: row.score) }
            guard row.info.isUsable else { return IconState.Slot(.absent) }
            // Tunnel coupé : pas de porteuse, l'icône met en avant le trafic direct (§3).
            let highlighted = up ? row.isCarrier : row.isDirect
            return IconState.Slot(highlighted ? .carrier : .ready, score: row.score)
        }
        let iconTunnel: IconState.Tunnel = !up ? .off : (inputs.health == .degraded ? .degraded : .up)
        let noRoute = !inputs.interfaces.contains(where: \.isUsable)

        return UIState(rows: rows, tunnel: inputs.tunnel, health: inputs.health, switchPhase: switching ? inputs.switchPhase : nil,
                       rttMs: inputs.rttMs, headline: headline,
                       icon: IconState(slots: Array(slots), tunnel: iconTunnel, noRoute: noRoute))
    }
}
