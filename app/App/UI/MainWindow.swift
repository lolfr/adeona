// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — fenêtre principale, refonte du 12/12 : barre latérale macOS standard, cinq pages.
// Les Réglages quittent la barre latérale : ils vivent dans la fenêtre Réglages (⌘,), scène
// `Settings` de AdeonaApp.

import AdeonaCore
import SwiftUI

enum MainPage: String, CaseIterable, Identifiable {
    case overview, connections, tunnel, statistics, journal

    var id: String { rawValue }

    var title: String {
        switch self {
        case .overview: return String(localized: "Aperçu")
        case .connections: return String(localized: "Connexions")
        case .tunnel: return String(localized: "Tunnel")
        case .statistics: return String(localized: "Statistiques")
        case .journal: return String(localized: "Journal")
        }
    }

    var symbol: String {
        switch self {
        case .overview: return "gauge.with.dots.needle.50percent"
        case .connections: return "wifi"
        case .tunnel: return "lock.shield"
        case .statistics: return "chart.bar.xaxis"
        case .journal: return "list.bullet.rectangle"
        }
    }
}

struct MainWindow: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        // La page vit dans le modèle : le menu ouvre la fenêtre sur la page voulue.
        let page = Binding<MainPage?>(get: { model.mainPage }, set: { if let chosen = $0 { model.mainPage = chosen } })
        NavigationSplitView {
            List(MainPage.allCases, selection: page) { entry in
                Label(entry.title, systemImage: entry.symbol).tag(entry)
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 200, max: 240)
            .safeAreaInset(edge: .bottom) {
                HeadlineDot(headline: model.state.headline)
                    .font(.callout)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16).padding(.vertical, 12)
            }
        } detail: {
            Group {
                switch model.mainPage {
                case .overview: OverviewView()
                case .connections: ConnectionsView()
                case .tunnel: TunnelView()
                case .statistics: StatisticsView()
                case .journal: JournalView()
                }
            }
            .navigationTitle(model.mainPage.title)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(minWidth: 900, minHeight: 620)
    }
}

/// Agent de barre des menus : l'app n'apparaît dans le Dock et dans ⌘Tab que tant qu'une de ses
/// fenêtres est ouverte (§2).
/// Ne fait vivre le contenu d'une scène que lorsqu'elle est affichée (allègement du 15/12).
/// SwiftUI garde la vue d'une fenêtre fermée et du panneau du menu, et continue de la réévaluer à
/// chaque changement du modèle : 3,7 % d'un cœur fenêtres fermées. Même signal que DockPresence
/// (apparition, disparition), éprouvé.
struct OnlyWhenShown: ViewModifier {
    @State private var shown = false

    func body(content: Content) -> some View {
        Group {
            if shown { content } else { Color.clear.frame(width: 1, height: 1) }
        }
        .onAppear { shown = true }
        .onDisappear { shown = false }
    }
}

struct DockPresence: ViewModifier {
    @MainActor private static var openWindows = 0

    func body(content: Content) -> some View {
        content
            .onAppear {
                Self.openWindows += 1
                NSApp.setActivationPolicy(.regular)
                // Un agent (LSUIElement) qui passe en .regular à chaud reçoit souvent l'icône
                // générique dans le Dock : on lui redonne celle du catalogue d'assets.
                if let icon = NSImage(named: "AppIcon") { NSApp.applicationIconImage = icon }
                NSApp.activate(ignoringOtherApps: true)
            }
            .onDisappear {
                Self.openWindows = max(0, Self.openWindows - 1)
                if Self.openWindows == 0 { NSApp.setActivationPolicy(.accessory) }
            }
    }
}
