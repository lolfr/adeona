// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — charte de l'interface, refonte du 12/12 : l'apparence standard de macOS.
//
// Couleurs et polices du système : l'app suit le mode clair ou sombre, la couleur d'accent et la
// taille de texte choisies par l'utilisateur. Les noms de la charte du 30/11 restent (les vues les
// emploient) mais pointent vers des couleurs sémantiques d'AppKit. Le monospace ne sert plus
// qu'aux valeurs techniques (`Theme.mono`) : adresses, clés, noms BSD.
// Daltonisme (§7) inchangé : la forme ou le mot portent la sévérité, la couleur vient en second.

import AppKit
import AdeonaCore
import SwiftUI

enum Theme {
    // MARK: Surfaces
    static let background = Color(nsColor: .windowBackgroundColor)
    /// Cartes et listes posées sur le fond de la fenêtre.
    static let panel = Color(nsColor: .controlBackgroundColor)
    static let rule = Color(nsColor: .separatorColor)

    // MARK: Texte
    static let text = Color.primary
    static let secondary = Color.secondary
    /// Titres de bloc : même gris que le texte secondaire (plus de capitales).
    static let label = Color.secondary
    static let inactive = Color(nsColor: .tertiaryLabelColor)

    // MARK: Couleurs d'état (variantes système, lisibles en clair comme en sombre)
    /// Réaction en cours, avertissement. Ancien « ambre ».
    static let amber = Color(nsColor: .systemOrange)
    static let green = Color(nsColor: .systemGreen)
    static let cyan = Color(nsColor: .systemTeal)
    static let red = Color(nsColor: .systemRed)
    static let accent = Color.accentColor

    // Séries des graphiques (refonte du 12/12) : bleu d'accent, indigo, orange, rose ; la forme du
    // trait les distingue d'abord (§7).
    static let indigo = Color(nsColor: .systemIndigo)
    static let pink = Color(nsColor: .systemPink)

    // Barre des menus, quand l'icône quitte le mode modèle (« Couleur en cas d'alerte »).
    static let menuBarAmber = NSColor.systemOrange
    static let menuBarRed = NSColor.systemRed

    static func color(for tone: Headline.Tone) -> Color {
        switch tone {
        case .good: return green
        case .warning: return amber
        case .bad: return red
        case .neutral: return secondary
        }
    }

    // MARK: Typographie — SF Pro aux tailles de macOS
    static let body: CGFloat = 13
    static let small: CGFloat = 11
    static let value: CGFloat = 15
    static let title: CGFloat = 22
    static let badge: CGFloat = 10

    static func font(_ size: CGFloat = body, weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight)
    }

    /// Valeurs techniques seulement.
    static func mono(_ size: CGFloat = small) -> Font {
        .system(size: size, design: .monospaced)
    }
}

// MARK: - Briques communes de la fenêtre

/// Carte : un titre en clair, un panneau arrondi.
/// Comme `Text` : un titre écrit en dur est traduit par le catalogue (lot 2bis), un titre déjà
/// calculé (`String`, venu de AdeonaCore) est montré tel quel.
struct Card<Content: View>: View {
    let title: Text?
    /// Prend toute la hauteur offerte (cartes côte à côte de même hauteur) ; le contenu reste en haut.
    var fillHeight = false
    @ViewBuilder let content: Content

    init(_ title: LocalizedStringKey, fillHeight: Bool = false, @ViewBuilder content: () -> Content) {
        self.title = Text(title)
        self.fillHeight = fillHeight
        self.content = content()
    }

    @_disfavoredOverload
    init<S: StringProtocol>(_ title: S, fillHeight: Bool = false, @ViewBuilder content: () -> Content) {
        self.title = Text(title)
        self.fillHeight = fillHeight
        self.content = content()
    }

    /// Titre déjà composé (`Block` de la page Statistiques).
    init(_ title: Text, fillHeight: Bool = false, @ViewBuilder content: () -> Content) {
        self.title = title
        self.fillHeight = fillHeight
        self.content = content()
    }

    init(fillHeight: Bool = false, @ViewBuilder content: () -> Content) {
        self.title = nil
        self.fillHeight = fillHeight
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title {
                title.font(.headline)
            }
            content
        }
        .frame(maxWidth: .infinity, maxHeight: fillHeight ? .infinity : nil, alignment: .topLeading)
        .padding(16)
        .background(Theme.panel, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.rule.opacity(0.6), lineWidth: 0.5))
    }
}

/// Jauge à quatre barres : le même nombre de barres que le mot de la qualité.
struct QualityMeter: View {
    let quality: Quality
    var height: CGFloat = 12

    var body: some View {
        HStack(alignment: .bottom, spacing: 2) {
            ForEach(0..<4, id: \.self) { bar in
                RoundedRectangle(cornerRadius: 1)
                    .fill(bar < quality.bars ? Theme.color(for: quality.tone) : Theme.inactive.opacity(0.5))
                    .frame(width: 3, height: height * CGFloat(bar + 1) / 4)
            }
        }
        .frame(height: height, alignment: .bottom)
        .accessibilityHidden(true)
    }
}

/// Jauge et mot, côte à côte.
struct QualityLabel: View {
    let quality: Quality

    var body: some View {
        HStack(spacing: 6) {
            QualityMeter(quality: quality)
            Text(quality.label)
                .foregroundStyle(quality.tone == .neutral ? Theme.secondary : Theme.color(for: quality.tone))
        }
        .font(.callout)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Qualité \(quality.label)")
    }
}

/// Étiquette courte (« EN COURS »).
struct Tag: View {
    let text: Text
    var tint: Color = .accentColor

    init(text: LocalizedStringKey, tint: Color = .accentColor) {
        self.text = Text(text)
        self.tint = tint
    }

    @_disfavoredOverload
    init<S: StringProtocol>(text: S, tint: Color = .accentColor) {
        self.text = Text(text)
        self.tint = tint
    }

    var body: some View {
        text.textCase(.uppercase)
            .font(.system(size: 10, weight: .semibold))
            .padding(.horizontal, 6).padding(.vertical, 2)
            .foregroundStyle(tint)
            .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
    }
}

/// Symbole SF d'une famille d'interface.
extension InterfaceKind {
    var symbol: String {
        switch self {
        case .wifi: return "wifi"
        case .ethernet: return "cable.connector.horizontal"
        case .iphone: return "iphone"
        case .mobileRouter: return "antenna.radiowaves.left.and.right"
        case .other: return "network"
        }
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255,
                  opacity: 1)
    }
}
