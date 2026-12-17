// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — icône de barre des menus, style « Barres » (consigne d'interface du 30/11, §4.2).
// Géométrie pure dans un cadre de 24 × 16 pt, origine EN HAUT À GAUCHE : une liste de formes que
// l'app ne fait que tracer. Testée par `swift test` sur les six états de référence (§4.5).

import CoreGraphics
import Foundation

/// Forme élémentaire d'une icône. Les opacités valent pour une image modèle (teinte du système).
public enum IconShape: Sendable, Equatable {
    case filledRect(CGRect, radius: CGFloat, opacity: CGFloat)
    case strokedRect(CGRect, radius: CGFloat, lineWidth: CGFloat, opacity: CGFloat)
    /// Trait à bouts ronds ; `dash` vide = trait plein.
    case line(from: CGPoint, to: CGPoint, lineWidth: CGFloat, dash: [CGFloat], opacity: CGFloat)
    /// Tracé ouvert à bouts ronds (style « Voies ») ; `dash` vide = trait plein.
    case path([PathStep], lineWidth: CGFloat, dash: [CGFloat], opacity: CGFloat)
    case filledCircle(center: CGPoint, radius: CGFloat, opacity: CGFloat)
    /// Anneau ; `dash` vide = trait plein.
    case strokedCircle(center: CGPoint, radius: CGFloat, lineWidth: CGFloat, dash: [CGFloat], opacity: CGFloat)
}

/// Pas d'un tracé, comme dans un chemin SVG (M, L, C).
public enum PathStep: Sendable, Equatable {
    case move(CGPoint)
    case line(CGPoint)
    case curve(to: CGPoint, control1: CGPoint, control2: CGPoint)
}

/// Dessin d'une icône selon le style choisi dans les réglages (§4.2 à §4.4).
public enum IconStyleKind: String, Sendable, CaseIterable {
    case bars, lanes, glyphs

    public func shapes(for state: IconState) -> [IconShape] {
        switch self {
        case .bars: return BarsIcon.shapes(for: state)
        case .lanes: return LanesIcon.shapes(for: state)
        case .glyphs: return GlyphsIcon.shapes(for: state)
        }
    }
}

public enum BarsIcon {
    public static let size = CGSize(width: 24, height: 16)
    static let barWidth: CGFloat = 4
    static let gap: CGFloat = 1.5
    static let baseline: CGFloat = 12

    /// Abscisse de chaque barre pour `count` interfaces, centrées dans les 24 pt.
    public static func barOrigins(count: Int) -> [CGFloat] {
        guard count > 0 else { return [] }
        let total = CGFloat(count) * barWidth + CGFloat(count - 1) * gap
        let start = (size.width - total) / 2
        return (0..<count).map { start + CGFloat($0) * (barWidth + gap) }
    }

    /// Hauteur d'une barre selon le score.
    public static func barHeight(score: Int) -> CGFloat {
        switch score {
        case 90...: return 11
        case 70..<90: return 9
        case 50..<70: return 7
        case 30..<50: return 5
        default: return 3
        }
    }

    public static func shapes(for state: IconState) -> [IconShape] {
        if state.noRoute { return noRoute() }
        let origins = barOrigins(count: state.slots.count)
        guard let first = origins.first, let last = origins.last else { return noRoute() }
        var shapes: [IconShape] = []

        for (slot, x) in zip(state.slots, origins) {
            let h = barHeight(score: slot.drawnScore)
            let full = CGRect(x: x, y: baseline - h, width: barWidth, height: h)
            let outline = CGRect(x: x + 0.5, y: baseline + 0.5 - h, width: 3, height: h - 1)
            switch slot.presence {
            case .absent:
                shapes.append(.filledRect(CGRect(x: x, y: 10.5, width: barWidth, height: 1.5), radius: 0.75, opacity: 0.3))
            case .ready:
                shapes.append(.filledRect(full, radius: 1, opacity: 0.4))
            case .target:
                shapes.append(.strokedRect(outline, radius: 0.8, lineWidth: 1, opacity: 1))
            case .carrier:
                // Tunnel dégradé : la porteuse passe en contour seul.
                if state.tunnel == .degraded {
                    shapes.append(.strokedRect(outline, radius: 0.8, lineWidth: 1, opacity: 1))
                } else {
                    shapes.append(.filledRect(full, radius: 1, opacity: 1))
                }
            }
        }

        // Rail : le tunnel. Plein s'il est sain, pointillé s'il est dégradé, absent s'il est coupé.
        let left = first - 0.5
        let right = last + barWidth + 0.5
        switch state.tunnel {
        case .up:
            shapes.append(.filledRect(CGRect(x: left, y: 13.5, width: right - left, height: 1.5), radius: 0.75, opacity: 1))
        case .degraded:
            shapes.append(.line(from: CGPoint(x: left, y: 14.25), to: CGPoint(x: right, y: 14.25),
                                lineWidth: 1.5, dash: [2.5, 2.5], opacity: 1))
        case .off:
            break
        }
        return shapes
    }

    /// Aucune route : trois tirets et une croix.
    static func noRoute() -> [IconShape] {
        var shapes = barOrigins(count: 3).map {
            IconShape.filledRect(CGRect(x: $0, y: baseline, width: barWidth, height: 1.5), radius: 0.75, opacity: 0.3)
        }
        shapes.append(.line(from: CGPoint(x: 8.5, y: 1.5), to: CGPoint(x: 15.5, y: 8.5), lineWidth: 1.6, dash: [], opacity: 1))
        shapes.append(.line(from: CGPoint(x: 15.5, y: 1.5), to: CGPoint(x: 8.5, y: 8.5), lineWidth: 1.6, dash: [], opacity: 1))
        return shapes
    }
}
