// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — icône de barre des menus, style « Voies » (consigne d'interface du 30/11, §4.3).
// Les routes convergent vers un nœud qui représente le hub. Ce style ne montre pas le score ; il
// est limité aux trois premières interfaces de l'ordre de repli. Cadre 24 × 16 pt, origine en
// haut à gauche.

import CoreGraphics
import Foundation

public enum LanesIcon {
    public static let maxLanes = 3
    public static let node = CGPoint(x: 18.5, y: 8)

    /// Les trois voies, de haut en bas : première, deuxième, troisième interface de l'ordre de repli.
    public static let lanes: [[PathStep]] = [
        // haut : M 1.5 3  H 7  C 11 3, 10 8, 14 8
        [.move(CGPoint(x: 1.5, y: 3)), .line(CGPoint(x: 7, y: 3)),
         .curve(to: CGPoint(x: 14, y: 8), control1: CGPoint(x: 11, y: 3), control2: CGPoint(x: 10, y: 8))],
        // milieu : M 1.5 8  H 14
        [.move(CGPoint(x: 1.5, y: 8)), .line(CGPoint(x: 14, y: 8))],
        // bas : M 1.5 13  H 7  C 11 13, 10 8, 14 8
        [.move(CGPoint(x: 1.5, y: 13)), .line(CGPoint(x: 7, y: 13)),
         .curve(to: CGPoint(x: 14, y: 8), control1: CGPoint(x: 11, y: 13), control2: CGPoint(x: 10, y: 8))],
    ]

    public static func shapes(for state: IconState) -> [IconShape] {
        if state.noRoute { return noRoute() }
        var shapes: [IconShape] = []
        for (slot, lane) in zip(state.slots.prefix(maxLanes), lanes) {
            switch slot.presence {
            case .absent:
                break   // voie absente : non dessinée
            case .ready:
                shapes.append(.path(lane, lineWidth: 1, dash: [], opacity: 0.55))
            case .carrier:
                shapes.append(.path(lane, lineWidth: 2.2, dash: [], opacity: 1))
            case .target:
                shapes.append(.path(lane, lineWidth: 2.2, dash: [2.2, 2], opacity: 1))
            }
        }
        // Le nœud : le hub. Plein s'il est sain, anneau pointillé s'il est dégradé, anneau s'il est coupé.
        switch state.tunnel {
        case .up:
            shapes.append(.filledCircle(center: node, radius: 3.3, opacity: 1))
        case .degraded:
            shapes.append(.strokedCircle(center: node, radius: 2.8, lineWidth: 1.3, dash: [2, 1.7], opacity: 1))
        case .off:
            shapes.append(.strokedCircle(center: node, radius: 2.8, lineWidth: 1.3, dash: [], opacity: 1))
        }
        return shapes
    }

    /// Aucune route : trois amorces de 4 pt et une croix à la place du nœud.
    static func noRoute() -> [IconShape] {
        var shapes: [IconShape] = [3, 8, 13].map { y in
            .line(from: CGPoint(x: 1.5, y: y), to: CGPoint(x: 5.5, y: y), lineWidth: 1, dash: [], opacity: 0.35)
        }
        shapes.append(.line(from: CGPoint(x: 15.5, y: 5), to: CGPoint(x: 21.5, y: 11), lineWidth: 1.6, dash: [], opacity: 1))
        shapes.append(.line(from: CGPoint(x: 21.5, y: 5), to: CGPoint(x: 15.5, y: 11), lineWidth: 1.6, dash: [], opacity: 1))
        return shapes
    }
}
