// SPDX-License-Identifier: AGPL-3.0-or-later
// Tests des styles d'icône « Voies » et « Glyphes » sur les six états de référence
// (consigne d'interface du 30/11, §4.3, §4.4, §4.5). Les « Barres » sont dans UIStateTests.

import CoreGraphics
import Testing
@testable import AdeonaCore

// Les six états de référence (§4.5) : Ethernet, Wi-Fi, iPhone.
private let allGood = IconState(slots: [.init(.ready, score: 78), .init(.carrier, score: 94), .init(.ready, score: 61, standby: true)], tunnel: .up)
private let iphoneAlone = IconState(slots: [.init(.absent), .init(.absent), .init(.carrier, score: 78)], tunnel: .up)
private let switching = IconState(slots: [.init(.target, score: 78), .init(.carrier, score: 94), .init(.ready, score: 61)], tunnel: .up)
private let degraded = IconState(slots: [.init(.ready, score: 78), .init(.carrier, score: 94), .init(.ready, score: 61)], tunnel: .degraded)
private let tunnelOff = IconState(slots: [.init(.ready, score: 78), .init(.carrier, score: 94), .init(.ready, score: 61)], tunnel: .off)
private let noRoute = IconState(slots: [.init(.absent), .init(.absent), .init(.absent)], tunnel: .off, noRoute: true)

// MARK: - Voies

private let top = LanesIcon.lanes[0], middle = LanesIcon.lanes[1], bottom = LanesIcon.lanes[2]
private func thin(_ lane: [PathStep]) -> IconShape { .path(lane, lineWidth: 1, dash: [], opacity: 0.55) }
private func thick(_ lane: [PathStep]) -> IconShape { .path(lane, lineWidth: 2.2, dash: [], opacity: 1) }
private let hubDisk = IconShape.filledCircle(center: CGPoint(x: 18.5, y: 8), radius: 3.3, opacity: 1)
private func hubRing(dash: [CGFloat]) -> IconShape {
    .strokedCircle(center: CGPoint(x: 18.5, y: 8), radius: 2.8, lineWidth: 1.3, dash: dash, opacity: 1)
}

@Test func lanePathsFollowTheSpec() {
    #expect(top == [.move(CGPoint(x: 1.5, y: 3)), .line(CGPoint(x: 7, y: 3)),
                    .curve(to: CGPoint(x: 14, y: 8), control1: CGPoint(x: 11, y: 3), control2: CGPoint(x: 10, y: 8))])
    #expect(middle == [.move(CGPoint(x: 1.5, y: 8)), .line(CGPoint(x: 14, y: 8))])
    #expect(bottom.first == .move(CGPoint(x: 1.5, y: 13)))
}

@Test func lanesReferenceStates() {
    #expect(LanesIcon.shapes(for: allGood) == [thin(top), thick(middle), thin(bottom), hubDisk])
    #expect(LanesIcon.shapes(for: iphoneAlone) == [thick(bottom), hubDisk], "voies absentes non dessinées")
    #expect(LanesIcon.shapes(for: switching)
            == [.path(top, lineWidth: 2.2, dash: [2.2, 2], opacity: 1), thick(middle), thin(bottom), hubDisk])
    #expect(LanesIcon.shapes(for: degraded) == [thin(top), thick(middle), thin(bottom), hubRing(dash: [2, 1.7])])
    #expect(LanesIcon.shapes(for: tunnelOff) == [thin(top), thick(middle), thin(bottom), hubRing(dash: [])],
            "tunnel coupé : la voie épaisse est celle du trafic direct, le nœud est un anneau")
}

@Test func lanesNoRouteAndFourthInterface() {
    let shapes = LanesIcon.shapes(for: noRoute)
    #expect(shapes.count == 5)
    #expect(shapes[0] == .line(from: CGPoint(x: 1.5, y: 3), to: CGPoint(x: 5.5, y: 3), lineWidth: 1, dash: [], opacity: 0.35))
    #expect(shapes[3] == .line(from: CGPoint(x: 15.5, y: 5), to: CGPoint(x: 21.5, y: 11), lineWidth: 1.6, dash: [], opacity: 1))
    // Limité aux trois premières interfaces de l'ordre de repli.
    let four = IconState(slots: [.init(.ready), .init(.carrier), .init(.ready), .init(.ready)], tunnel: .up)
    #expect(LanesIcon.shapes(for: four).count == 4, "trois voies et le nœud")
}

// MARK: - Glyphes

private func ring(_ x: CGFloat, dash: [CGFloat] = []) -> IconShape {
    .strokedCircle(center: CGPoint(x: x, y: 6.5), radius: 3, lineWidth: 1, dash: dash, opacity: 1)
}
private func strong(_ x: CGFloat) -> [IconShape] { [ring(x), .filledCircle(center: CGPoint(x: x, y: 6.5), radius: 1.4, opacity: 1)] }
private func fair(_ x: CGFloat) -> [IconShape] { [ring(x), .strokedCircle(center: CGPoint(x: x, y: 6.5), radius: 1.1, lineWidth: 0.9, dash: [], opacity: 1)] }
private func dot(_ x: CGFloat) -> [IconShape] { [.filledCircle(center: CGPoint(x: x, y: 6.5), radius: 0.8, opacity: 0.4)] }
private func rail(_ x: CGFloat) -> IconShape { .filledRect(CGRect(x: x - 3.5, y: 12.5, width: 7, height: 1.5), radius: 0.75, opacity: 1) }
private func dashedRail(_ x: CGFloat) -> IconShape {
    .line(from: CGPoint(x: x - 3.5, y: 13.25), to: CGPoint(x: x + 3.5, y: 13.25), lineWidth: 1.5, dash: [1.6, 1.4], opacity: 1)
}

@Test func glyphCentersAndThresholds() {
    #expect(GlyphsIcon.centers(count: 3) == [5, 12, 19])
    #expect(GlyphsIcon.centers(count: 1) == [12])
    #expect(GlyphsIcon.centers(count: 4) == [3, 9, 15, 21], "quatre glyphes tiennent dans les 24 pt")
    #expect(GlyphsIcon.glyph(for: .init(.ready, score: 90)) == .strong)
    #expect(GlyphsIcon.glyph(for: .init(.ready, score: 89)) == .fair)
    #expect(GlyphsIcon.glyph(for: .init(.ready, score: 50)) == .fair)
    #expect(GlyphsIcon.glyph(for: .init(.ready, score: 49)) == .weak)
    #expect(GlyphsIcon.glyph(for: .init(.ready, score: 95, standby: true)) == .standby)
    #expect(GlyphsIcon.glyph(for: .init(.absent)) == .absent)
    #expect(GlyphsIcon.glyph(for: .init(.ready)) == .fair, "sans score (avant F1) : 70, donc ◎ comme dans le menu")
}

@Test func glyphsReferenceStates() {
    // Tout va bien : ◎ Ethernet, ◉ Wi-Fi avec son rail, ◌ iPhone en veille.
    #expect(GlyphsIcon.shapes(for: allGood) == fair(5) + strong(12) + [rail(12)] + [ring(19, dash: [1.6, 1.5])])
    #expect(GlyphsIcon.shapes(for: iphoneAlone) == dot(5) + dot(12) + fair(19) + [rail(19)])
    // Bascule en cours : rail plein sous la porteuse, pointillé sous la cible.
    #expect(GlyphsIcon.shapes(for: switching) == fair(5) + [dashedRail(5)] + strong(12) + [rail(12)] + fair(19))
    // Tunnel dégradé : la porteuse passe en ○, son rail en pointillé.
    #expect(GlyphsIcon.shapes(for: degraded) == fair(5) + [ring(12), dashedRail(12)] + fair(19))
    // Tunnel coupé : pas de rail.
    #expect(GlyphsIcon.shapes(for: tunnelOff) == fair(5) + strong(12) + fair(19))
}

@Test func glyphsNoRouteIsThreeCrosses() {
    let shapes = GlyphsIcon.shapes(for: noRoute)
    #expect(shapes.count == 6)
    #expect(shapes[0] == .line(from: CGPoint(x: 5 - 2.2, y: 6.5 - 2.2), to: CGPoint(x: 5 + 2.2, y: 6.5 + 2.2), lineWidth: 1.2, dash: [], opacity: 1))
}

// MARK: - Les trois styles

@Test func everyStyleDrawsEveryReferenceState() {
    for style in IconStyleKind.allCases {
        for state in [allGood, iphoneAlone, switching, degraded, tunnelOff, noRoute] {
            #expect(!style.shapes(for: state).isEmpty, "\(style.rawValue)")
        }
    }
    #expect(IconStyleKind.bars.shapes(for: allGood) == BarsIcon.shapes(for: allGood))
    #expect(IconStyleKind(rawValue: "lanes") == .lanes)
}
