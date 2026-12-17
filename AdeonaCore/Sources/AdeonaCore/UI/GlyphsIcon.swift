// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — icône de barre des menus, style « Glyphes » (consigne d'interface du 30/11, §4.4).
// Un glyphe de sévérité par interface, les mêmes que dans le menu (◉ ◎ ○ ◌ ✕ ·), et un rail sous
// celle qui porte le tunnel. Cadre 24 × 16 pt, origine en haut à gauche.
//
// Seuils score → glyphe : ceux de la consigne (≥ 90, ≥ 50). Ceux de la v1 n'ont pas été retrouvés
// (§9.1) ; s'ils le sont, c'est `glyph(for:)` qu'il faut aligner.

import CoreGraphics
import Foundation

public enum GlyphsIcon {
    static let centerY: CGFloat = 6.5
    static let ringRadius: CGFloat = 3

    public enum Glyph: Sendable, Equatable {
        /// ◉ score ≥ 90
        case strong
        /// ◎ score ≥ 50
        case fair
        /// ○ score < 50
        case weak
        /// ◌ veille, mode éco
        case standby
        /// ✕ panne
        case failed
        /// · absente
        case absent
    }

    /// Abscisse du centre de chaque glyphe. Trois interfaces : 5, 12, 19 (§4.4). Quatre : l'écart
    /// passe de 7 à 6 pt pour tenir dans les 24 pt (les anneaux se touchent).
    public static func centers(count: Int) -> [CGFloat] {
        guard count > 0 else { return [] }
        let spacing: CGFloat = count >= 4 ? 6 : 7
        let first = 12 - CGFloat(count - 1) * spacing / 2
        return (0..<count).map { first + CGFloat($0) * spacing }
    }

    public static func glyph(for slot: IconState.Slot) -> Glyph {
        if slot.presence == .absent { return .absent }
        // Score de 0 : aucun écho ne revient par cette interface (cadrage F1, T3).
        if slot.score == 0 { return .failed }
        if slot.standby { return .standby }
        switch slot.drawnScore {
        case 90...: return .strong
        case 50..<90: return .fair
        default: return .weak
        }
    }

    public static func shapes(for state: IconState) -> [IconShape] {
        if state.noRoute {
            // Aucune route : trois croix.
            return centers(count: 3).flatMap { cross(at: $0) }
        }
        var shapes: [IconShape] = []
        let switching = state.slots.contains { $0.presence == .target }
        for (slot, x) in zip(state.slots, centers(count: state.slots.count)) {
            let isCarrier = slot.presence == .carrier
            // Tunnel dégradé : la porteuse passe en ○.
            let drawn = isCarrier && state.tunnel == .degraded ? Glyph.weak : glyph(for: slot)
            shapes.append(contentsOf: draw(drawn, at: x))

            // Rail : plein sous la porteuse, pointillé si le tunnel est dégradé, absent s'il est coupé.
            if isCarrier, state.tunnel != .off {
                if state.tunnel == .degraded {
                    shapes.append(dashedRail(at: x))
                } else {
                    shapes.append(.filledRect(CGRect(x: x - 3.5, y: 12.5, width: 7, height: 1.5), radius: 0.75, opacity: 1))
                }
            }
            // Bascule en cours : rail pointillé sous la cible.
            if slot.presence == .target, switching, state.tunnel != .off {
                shapes.append(dashedRail(at: x))
            }
        }
        return shapes
    }

    static func dashedRail(at x: CGFloat) -> IconShape {
        .line(from: CGPoint(x: x - 3.5, y: 13.25), to: CGPoint(x: x + 3.5, y: 13.25), lineWidth: 1.5, dash: [1.6, 1.4], opacity: 1)
    }

    static func cross(at x: CGFloat) -> [IconShape] {
        let reach: CGFloat = 2.2
        return [
            .line(from: CGPoint(x: x - reach, y: centerY - reach), to: CGPoint(x: x + reach, y: centerY + reach), lineWidth: 1.2, dash: [], opacity: 1),
            .line(from: CGPoint(x: x + reach, y: centerY - reach), to: CGPoint(x: x - reach, y: centerY + reach), lineWidth: 1.2, dash: [], opacity: 1),
        ]
    }

    static func draw(_ glyph: Glyph, at x: CGFloat) -> [IconShape] {
        let center = CGPoint(x: x, y: centerY)
        let ring = IconShape.strokedCircle(center: center, radius: ringRadius, lineWidth: 1, dash: [], opacity: 1)
        switch glyph {
        case .strong: return [ring, .filledCircle(center: center, radius: 1.4, opacity: 1)]
        case .fair: return [ring, .strokedCircle(center: center, radius: 1.1, lineWidth: 0.9, dash: [], opacity: 1)]
        case .weak: return [ring]
        case .standby: return [.strokedCircle(center: center, radius: ringRadius, lineWidth: 1, dash: [1.6, 1.5], opacity: 1)]
        case .failed: return cross(at: x)
        case .absent: return [.filledCircle(center: center, radius: 0.8, opacity: 0.4)]
        }
    }
}
