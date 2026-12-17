// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — icône de barre des menus (consigne du 30/11, §4).
// L'icône ne lit jamais le moteur : elle reçoit un `IconState` et TRACE les formes calculées par
// AdeonaCore (`BarsIcon.shapes`). Changer de style ne touche à rien d'autre.

import AppKit
import AdeonaCore
import SwiftUI

enum MenuBarIconRenderer {
    /// Image de 24 × 16 pt. Sans `tint`, image modèle : la barre des menus la teinte (claire ou
    /// sombre). Avec `tint` (alerte), elle porte sa propre couleur.
    static func image(for state: IconState, style: Preferences.IconStyle, tint: NSColor?) -> NSImage {
        // Les trois styles dessinent le MÊME état : seule la géométrie (AdeonaCore) change.
        let kind: IconStyleKind
        switch style {
        case .bars: kind = .bars
        case .lanes: kind = .lanes
        case .glyphs: kind = .glyphs
        }
        let shapes = kind.shapes(for: state)
        let color = tint ?? .black
        // `flipped: true` : origine en haut à gauche, comme la géométrie de la consigne.
        let image = NSImage(size: BarsIcon.size, flipped: true) { _ in
            for shape in shapes { draw(shape, color: color) }
            return true
        }
        image.isTemplate = tint == nil
        return image
    }

    private static func draw(_ shape: IconShape, color: NSColor) {
        switch shape {
        case .filledRect(let rect, let radius, let opacity):
            color.withAlphaComponent(opacity).setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
        case .strokedRect(let rect, let radius, let lineWidth, let opacity):
            color.withAlphaComponent(opacity).setStroke()
            let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
            path.lineWidth = lineWidth
            path.stroke()
        case .line(let from, let to, let lineWidth, let dash, let opacity):
            color.withAlphaComponent(opacity).setStroke()
            let path = NSBezierPath()
            path.move(to: from)
            path.line(to: to)
            path.lineWidth = lineWidth
            path.lineCapStyle = .round
            if !dash.isEmpty { path.setLineDash(dash, count: dash.count, phase: 0) }
            path.stroke()
        case .path(let steps, let lineWidth, let dash, let opacity):
            color.withAlphaComponent(opacity).setStroke()
            let path = NSBezierPath()
            for step in steps {
                switch step {
                case .move(let point): path.move(to: point)
                case .line(let point): path.line(to: point)
                case .curve(let to, let control1, let control2): path.curve(to: to, controlPoint1: control1, controlPoint2: control2)
                }
            }
            path.lineWidth = lineWidth
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            if !dash.isEmpty { path.setLineDash(dash, count: dash.count, phase: 0) }
            path.stroke()
        case .filledCircle(let center, let radius, let opacity):
            color.withAlphaComponent(opacity).setFill()
            NSBezierPath(ovalIn: Self.box(center, radius)).fill()
        case .strokedCircle(let center, let radius, let lineWidth, let dash, let opacity):
            color.withAlphaComponent(opacity).setStroke()
            let path = NSBezierPath(ovalIn: Self.box(center, radius))
            path.lineWidth = lineWidth
            if !dash.isEmpty { path.setLineDash(dash, count: dash.count, phase: 0) }
            path.stroke()
        }
    }

    private static func box(_ center: CGPoint, _ radius: CGFloat) -> CGRect {
        CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
    }
}

/// Ce que dessine l'étiquette du `MenuBarExtra`, réduit à ce qui se voit (allègement du 15/12) :
/// le modèle ne la republie que si ce dessin change. Le RTT n'y entre que s'il est affiché.
struct MenuBarLabelState: Equatable {
    enum Tint: Equatable { case none, amber, red }

    var icon: IconState
    var style: Preferences.IconStyle
    var tint: Tint
    var sideText: String?
    var accessibility: String

    @MainActor
    init(state: UIState, prefs: Preferences) {
        icon = state.icon
        style = prefs.iconStyle
        // « Couleur en cas d'alerte » : ambre si le tunnel est dégradé, rouge sans aucune route.
        if !prefs.alertColor { tint = .none }
        else if state.icon.noRoute { tint = .red }
        else if state.icon.tunnel == .degraded { tint = .amber }
        else { tint = .none }
        switch prefs.iconText {
        case .none:
            sideText = nil
        case .rtt:
            sideText = state.tunnel == .up ? state.rttMs.map { String(format: "%.0f ms", $0) } : nil
        case .interface:
            sideText = (state.carrier ?? state.direct)?.displayName
        }
        accessibility = state.accessibilityLabel
    }
}

/// Étiquette du `MenuBarExtra` : l'icône, et le texte optionnel à côté (§4.1). Elle ne lit que
/// `menuBarLabel`, jamais l'état complet.
struct MenuBarLabel: View {
    let model: AppModel

    var body: some View {
        if let label = model.menuBarLabel {
            HStack(spacing: 4) {
                Image(nsImage: MenuBarIconRenderer.image(for: label.icon, style: label.style, tint: color(label.tint)))
                if let text = label.sideText {
                    Text(text).monospacedDigit()
                }
            }
            .accessibilityLabel(label.accessibility)
        } else {
            // Les premières millisecondes, avant le premier calcul de l'état.
            Image(systemName: "network")
        }
    }

    private func color(_ tint: MenuBarLabelState.Tint) -> NSColor? {
        switch tint {
        case .none: return nil
        case .amber: return Theme.menuBarAmber
        case .red: return Theme.menuBarRed
        }
    }
}
