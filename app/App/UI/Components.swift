// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — briques partagées par la fenêtre et le menu (refonte du 12/12).

import AdeonaCore
import SwiftUI

/// Courbe miniature : le temps de réponse de chaque tour, du plus ancien au plus récent. Un tour
/// sans réponse coupe le trait (pas de donnée inventée entre deux points).
struct Sparkline: View {
    let values: [Double?]
    var color: Color = .accentColor

    var body: some View {
        Canvas { context, size in
            let known = values.compactMap { $0 }
            guard values.count > 1, let low = known.min(), let high = known.max() else { return }
            let span = max(high - low, 1)
            let step = size.width / CGFloat(values.count - 1)
            var path = Path()
            var drawing = false
            for (index, value) in values.enumerated() {
                guard let value else { drawing = false; continue }
                let point = CGPoint(x: CGFloat(index) * step,
                                    y: size.height - 1 - CGFloat((value - low) / span) * (size.height - 2))
                if drawing { path.addLine(to: point) } else { path.move(to: point) }
                drawing = true
            }
            context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
        }
    }
}

/// Ligne secondaire : un texte de AdeonaCore et son ton.
struct SmallLine: View {
    let line: LineText
    init(_ line: LineText) { self.line = line }

    var body: some View {
        Text(line.text)
            .font(.callout)
            .foregroundStyle(Theme.color(for: line.tone))
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Un événement : symbole de criticité (la forme d'abord), heure locale, texte.
struct EventRow: View {
    let event: AppEvent
    let withDate: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: Self.symbol(event.severity))
                .foregroundStyle(Theme.color(for: event.severity.tone))
                .frame(width: 16)
                .accessibilityHidden(true)
            Text(withDate ? event.date.formatted(.dateTime.day().month(.abbreviated).hour().minute().second())
                          : event.date.formatted(date: .omitted, time: .shortened))
                .foregroundStyle(Theme.secondary).monospacedDigit()
                .frame(width: withDate ? 130 : 48, alignment: .leading)
            if withDate {
                Text(PlainText.eventKind(event.kind)).foregroundStyle(Theme.secondary)
                    .frame(width: 100, alignment: .leading)
            }
            Text(event.text).fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .font(.callout)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(verbatim: "\(event.severity.spokenLabel), \(PlainText.eventKind(event.kind)), \(event.text)"))
    }

    static func symbol(_ severity: AppEvent.Severity) -> String {
        switch severity {
        case .good: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.circle.fill"
        case .bad: return "xmark.circle.fill"
        }
    }
}

/// Grand symbole rond de l'état général.
struct HeadlineBadge: View {
    let headline: Headline
    var size: CGFloat = 56

    var body: some View {
        let tint = headline.tone == .neutral ? Theme.secondary : Theme.color(for: headline.tone)
        Image(systemName: Self.symbol(headline))
            .font(.system(size: size * 0.46, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: size, height: size)
            .background(tint.opacity(0.14), in: Circle())
            .accessibilityHidden(true)
    }

    static func symbol(_ headline: Headline) -> String {
        switch headline {
        case .allGood: return "checkmark.shield.fill"
        case .switching, .recovering: return "arrow.triangle.2.circlepath"
        case .degraded: return "exclamationmark.triangle.fill"
        case .connecting: return "ellipsis"
        case .off: return "shield.slash"
        }
    }
}

/// Puce d'état de la barre latérale et du menu.
struct HeadlineDot: View {
    let headline: Headline

    var body: some View {
        Label {
            Text(PlainText.title(headline))
        } icon: {
            Image(systemName: HeadlineBadge.symbol(headline))
                .foregroundStyle(headline.tone == .neutral ? Theme.secondary : Theme.color(for: headline.tone))
        }
    }
}

/// Paire libellé / valeur des onglets « Détails techniques ». Le libellé écrit en dur est traduit
/// par le catalogue ; la valeur est montrée telle quelle.
struct TechRow: View {
    let label: LocalizedStringKey
    let value: String

    init(_ label: LocalizedStringKey, _ value: String) {
        self.label = label
        self.value = value
    }

    var body: some View {
        GridRow {
            Text(label).foregroundStyle(Theme.secondary).gridColumnAlignment(.leading)
            Text(value).font(Theme.mono(12)).textSelection(.enabled)
                .lineLimit(1).truncationMode(.middle)
                .gridColumnAlignment(.leading)
        }
    }
}
