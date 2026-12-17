// SPDX-License-Identifier: AGPL-3.0-or-later
// Tests de l'état dérivé de l'interface et de l'icône « Barres » (consigne d'interface du 30/11,
// §3, §4.2, §4.5, §5.2). Aucune vue : des valeurs.

import CoreGraphics
import Testing
@testable import AdeonaCore

private let ethernet = InterfaceInfo(name: "en3", index: 22, displayName: "USB 10/100/1000 LAN", isUp: true, hasIPv4: true)
private let wifi = InterfaceInfo(name: "en0", index: 5, displayName: "Wi-Fi", isUp: true, hasIPv4: true)
private let iphone = InterfaceInfo(name: "en7", index: 16, displayName: "iPhone USB", isUp: true, hasIPv4: true)
private let bluetooth = InterfaceInfo(name: "en8", index: 9, displayName: "Bluetooth PAN", isUp: false, hasIPv4: false)
private func down(_ info: InterfaceInfo) -> InterfaceInfo {
    InterfaceInfo(name: info.name, index: info.index, displayName: info.displayName, isUp: false, hasIPv4: false)
}
private let all = [wifi, iphone, ethernet, bluetooth]   // dans l'ordre des index, pas de repli

// MARK: - Ordre de repli

@Test func classifiesInterfaceKinds() {
    #expect(ethernet.kind == .ethernet)
    #expect(wifi.kind == .wifi)
    #expect(iphone.kind == .iphone)
    #expect(bluetooth.kind == .other)
    #expect(InterfaceKind.classify(displayName: "Thunderbolt Bridge", bsdName: "bridge0") == .other)
    #expect(InterfaceKind.classify(displayName: "utun5", bsdName: "utun5") == .other)
}

@Test func standardOrderIsEthernetWifiIphoneThenOthers() {
    #expect(FallbackOrder.standard.sorted(all).map(\.name) == ["en3", "en0", "en7", "en8"])
    #expect(FallbackOrder.standard.candidates(all, excluding: 5) == [22, 16], "utilisables, sans la courante")
}

@Test func customOrderAndBadPreferences() {
    let phoneFirst = FallbackOrder(rawValues: ["iphone", "wifi", "ethernet"])
    #expect(phoneFirst.sorted(all).map(\.name) == ["en7", "en0", "en3", "en8"])
    #expect(FallbackOrder(rawValues: nil) == .standard)
    #expect(FallbackOrder(rawValues: ["n'importe quoi", "other"]) == .standard)
    #expect(FallbackOrder(rawValues: ["wifi", "wifi"]).kinds == [.wifi], "doublons retirés")
    // Une famille absente de la liste passe après les autres, avant « autres ».
    #expect(FallbackOrder(rawValues: ["wifi"]).sorted(all).map(\.name) == ["en0", "en7", "en3", "en8"])
}

// MARK: - Routeur mobile branché en Ethernet (cadrage du 06/12)

@Test func mobileSubnetsParseAndMatch() {
    #expect(MobileSubnets.standard.text == "192.168.10.0/24")
    #expect(MobileSubnets.standard.contains("192.168.10.2"))
    #expect(!MobileSubnets.standard.contains("192.168.0.20"))
    #expect(!MobileSubnets.standard.contains("pas une adresse"))
    let several = MobileSubnets(text: " 192.168.10.0/24,\n10.20.0.0/16 ; illisible fd00::/8 0.0.0.0/0 ")
    #expect(several.text == "192.168.10.0/24, 10.20.0.0/16", "illisible, IPv6 et /0 ignorés")
    #expect(several.contains("10.20.3.4"))
    #expect(MobileSubnets(text: "").prefixes.isEmpty)
    #expect(!MobileSubnets.none.contains("192.168.10.2"))
}

@Test func ethernetInAMobileSubnetIsAMobileRouter() {
    func kind(_ display: String, _ bsd: String, _ ipv4: [String]) -> InterfaceKind {
        InterfaceKind.classify(displayName: display, bsdName: bsd, ipv4: ipv4, mobile: .standard)
    }
    #expect(kind("DockCaseAxUSBToLAN", "en2", ["192.168.10.2"]) == .mobileRouter)
    // Le même dock sur un Ethernet ordinaire, ou sans adresse : Ethernet.
    #expect(kind("DockCaseAxUSBToLAN", "en2", ["192.168.0.50"]) == .ethernet)
    #expect(kind("DockCaseAxUSBToLAN", "en2", []) == .ethernet)
    // Wi-Fi et iPhone ne sont jamais reclassés, même dans la plage.
    #expect(kind("Wi-Fi", "en0", ["192.168.10.7"]) == .wifi)
    #expect(kind("iPhone USB", "en3", ["192.168.10.7"]) == .iphone)
    // Sans réseau déclaré, rien ne change.
    #expect(InterfaceKind.classify(displayName: "DockCaseAxUSBToLAN", bsdName: "en2", ipv4: ["192.168.10.2"]) == .ethernet)
    #expect(InterfaceKind.mobileRouter.isMetered && InterfaceKind.iphone.isMetered)
    #expect(!InterfaceKind.ethernet.isMetered && !InterfaceKind.wifi.isMetered)
}

@Test func mobileRouterComesLastAndTunnelPrefersWifi() {
    let router = InterfaceInfo(name: "en2", index: 22, displayName: "DockCaseAxUSBToLAN", isUp: true, hasIPv4: true, kind: .mobileRouter)
    let links = [wifi, iphone, router]
    #expect(FallbackOrder.standard.sorted(links).map(\.name) == ["en0", "en7", "en2"])
    // Le Wi-Fi tombe : l'iPhone d'abord, le routeur ensuite.
    #expect(FallbackOrder.standard.candidates(links, excluding: 5) == [16, 22])
    // Sur le routeur, le Wi-Fi est mieux classé : c'est lui que vise le retour automatique.
    #expect(FallbackOrder.standard.rank(.wifi) < FallbackOrder.standard.rank(.mobileRouter))
}

@Test func savedOrderGainsTheNewFamilyAtTheEnd() {
    let saved = FallbackOrder(rawValues: ["wifi", "ethernet", "iphone"])
    #expect(saved.completed.kinds == [.wifi, .ethernet, .iphone, .mobileRouter], "l'ordre choisi est gardé")
    #expect(FallbackOrder.standard.completed == .standard)
    #expect(FallbackOrder(rawValues: ["mobileRouter", "wifi"]).completed.kinds == [.mobileRouter, .wifi, .ethernet, .iphone])
}

// MARK: - Étapes de la bascule gardée

@MainActor
@Test func guardReportsPhasesOnCommit() async {
    let guardian = SwitchGuard(route: FakeRoute(.ok), echo: FakeEcho(40), tunnel: FakeTunnel(), verifier: FakeVerifier([.ok(ms: 120)]))
    var phases: [SwitchPhase] = []
    let report = await guardian.switchTo(target: 22, from: 5, endpoint: Endpoint(host: "198.51.100.1", port: 51820)) { phases.append($0) }
    #expect(report.outcome == .committed)
    #expect(phases == [.preflight, .pin, .verify])
}

@MainActor
@Test func guardReportsRollbackPhase() async {
    let guardian = SwitchGuard(route: FakeRoute(.ok), echo: FakeEcho(40), tunnel: FakeTunnel(), verifier: FakeVerifier([.noReply, .ok(ms: 90)]))
    var phases: [SwitchPhase] = []
    let report = await guardian.switchTo(target: 22, from: 5, endpoint: Endpoint(host: "198.51.100.1", port: 51820)) { phases.append($0) }
    #expect(report.outcome == .rolledBack)
    #expect(phases == [.preflight, .pin, .verify, .rollback])
}

@MainActor
@Test func guardStopsAtPreflightWhenRefused() async {
    let guardian = SwitchGuard(route: FakeRoute(.ok), echo: FakeEcho(nil), tunnel: FakeTunnel(), verifier: FakeVerifier([]))
    var phases: [SwitchPhase] = []
    let report = await guardian.switchTo(target: 22, from: 5, endpoint: Endpoint(host: "198.51.100.1", port: 51820)) { phases.append($0) }
    #expect(report.outcome == .refused)
    #expect(phases == [.preflight])
}

// MARK: - Dérivation de l'état

@Test func tunnelOffHighlightsDirectTraffic() {
    let state = UIState.derive(UIInputs(interfaces: all, tunnel: .off, carrierIndex: 5, directName: "en0"))
    #expect(state.headline == .off)
    #expect(state.carrier == nil, "tunnel coupé : pas de porteuse, même si un index traîne")
    #expect(state.direct?.name == "en0")
    #expect(state.icon.tunnel == .off)
    #expect(state.icon.slots.map(\.presence) == [.ready, .carrier, .ready], "Bluetooth inactif hors de l'icône")
    #expect(state.accessibilityLabel == "Adeona, tunnel coupé, Wi-Fi")
}

@Test func tunnelUpAndHealthy() {
    let state = UIState.derive(UIInputs(interfaces: all, tunnel: .up, carrierIndex: 5, health: .healthy, directName: "en0", rttMs: 23))
    #expect(state.headline == .allGood)
    #expect(state.headline.glyph == "◉")
    #expect(state.rows.map(\.info.name) == ["en3", "en0", "en7", "en8"])
    #expect(state.carrier?.name == "en0")
    #expect(state.icon == IconState(slots: [.init(.ready), .init(.carrier), .init(.ready)], tunnel: .up))
}

@Test func suspectHealthChangesNothing() {
    let state = UIState.derive(UIInputs(interfaces: all, tunnel: .up, carrierIndex: 5, health: .suspect(misses: 2)))
    #expect(state.headline == .allGood, "un écho perdu isolé ne fait pas bouger l'en-tête")
    #expect(state.icon.tunnel == .up)
}

@Test func degradedAndRecovering() {
    let degraded = UIState.derive(UIInputs(interfaces: all, tunnel: .up, carrierIndex: 5, health: .degraded))
    #expect(degraded.headline == .degraded)
    #expect(degraded.headline.tone == .bad)
    #expect(degraded.icon.tunnel == .degraded)
    let recovering = UIState.derive(UIInputs(interfaces: all, tunnel: .up, carrierIndex: 5, health: .recovering))
    #expect(recovering.headline == .recovering)
    #expect(recovering.icon.tunnel == .up)
}

@Test func switchInProgressMarksTheTarget() {
    let state = UIState.derive(UIInputs(interfaces: all, tunnel: .up, carrierIndex: 5, health: .healthy,
                                        switchPhase: .verify, switchTarget: 22))
    #expect(state.headline == .switching)
    #expect(state.switchPhase == .verify)
    #expect(state.rows.first(where: \.isSwitchTarget)?.info.name == "en3")
    #expect(state.icon.slots.map(\.presence) == [.target, .carrier, .ready])
}

@Test func connectingAndStaleSwitchPhase() {
    let state = UIState.derive(UIInputs(interfaces: all, tunnel: .connecting, switchPhase: .pin, switchTarget: 22))
    #expect(state.headline == .connecting)
    #expect(state.switchPhase == nil, "pas de bascule sans tunnel monté")
    #expect(state.icon.tunnel == .off)
}

@Test func noUsableInterfaceIsNoRoute() {
    let state = UIState.derive(UIInputs(interfaces: [down(ethernet), down(wifi), down(iphone)], tunnel: .off))
    #expect(state.icon.noRoute)
    #expect(state.icon.slots.allSatisfy { $0.presence == .absent })
}

@Test func iconShowsAtMostFourSlots() {
    let many = (0..<6).map { InterfaceInfo(name: "en\($0)", index: UInt32(10 + $0), displayName: "Ethernet \($0)", isUp: true, hasIPv4: true) }
    #expect(UIState.derive(UIInputs(interfaces: many, tunnel: .off)).icon.slots.count == 4)
}

// MARK: - Icône « Barres » : géométrie et six états de référence (§4.5)

private func filled(_ x: CGFloat, _ h: CGFloat, _ opacity: CGFloat) -> IconShape {
    .filledRect(CGRect(x: x, y: 12 - h, width: 4, height: h), radius: 1, opacity: opacity)
}
private func outline(_ x: CGFloat, _ h: CGFloat) -> IconShape {
    .strokedRect(CGRect(x: x + 0.5, y: 12.5 - h, width: 3, height: h - 1), radius: 0.8, lineWidth: 1, opacity: 1)
}
private func absentDash(_ x: CGFloat) -> IconShape {
    .filledRect(CGRect(x: x, y: 10.5, width: 4, height: 1.5), radius: 0.75, opacity: 0.3)
}
private let rail = IconShape.filledRect(CGRect(x: 4, y: 13.5, width: 16, height: 1.5), radius: 0.75, opacity: 1)

@Test func barOriginsAndHeights() {
    #expect(BarsIcon.barOrigins(count: 3) == [4.5, 10, 15.5])
    #expect(BarsIcon.barOrigins(count: 1) == [10])
    #expect(BarsIcon.barOrigins(count: 4) == [1.75, 7.25, 12.75, 18.25])
    #expect([95, 90, 89, 70, 69, 50, 49, 30, 29, 0].map(BarsIcon.barHeight(score:)) == [11, 11, 9, 9, 7, 7, 5, 5, 3, 3])
}

@Test func referenceAllGoodViaWifi() {
    let state = IconState(slots: [.init(.ready, score: 78), .init(.carrier, score: 94), .init(.ready, score: 61, standby: true)], tunnel: .up)
    #expect(BarsIcon.shapes(for: state) == [filled(4.5, 9, 0.4), filled(10, 11, 1), filled(15.5, 7, 0.4), rail])
}

@Test func referenceIphoneAlone() {
    let state = IconState(slots: [.init(.absent), .init(.absent), .init(.carrier, score: 78)], tunnel: .up)
    #expect(BarsIcon.shapes(for: state) == [absentDash(4.5), absentDash(10), filled(15.5, 9, 1), rail])
}

@Test func referenceSwitchToEthernet() {
    let state = IconState(slots: [.init(.target, score: 78), .init(.carrier, score: 94), .init(.ready, score: 61)], tunnel: .up)
    #expect(BarsIcon.shapes(for: state) == [outline(4.5, 9), filled(10, 11, 1), filled(15.5, 7, 0.4), rail])
}

@Test func referenceDegradedTunnel() {
    let state = IconState(slots: [.init(.ready, score: 78), .init(.carrier, score: 94), .init(.ready, score: 61)], tunnel: .degraded)
    let dashedRail = IconShape.line(from: CGPoint(x: 4, y: 14.25), to: CGPoint(x: 20, y: 14.25), lineWidth: 1.5, dash: [2.5, 2.5], opacity: 1)
    #expect(BarsIcon.shapes(for: state) == [filled(4.5, 9, 0.4), outline(10, 11), filled(15.5, 7, 0.4), dashedRail])
}

@Test func referenceTunnelOffDirectTraffic() {
    let state = IconState(slots: [.init(.ready, score: 78), .init(.carrier, score: 94), .init(.ready, score: 61)], tunnel: .off)
    #expect(BarsIcon.shapes(for: state) == [filled(4.5, 9, 0.4), filled(10, 11, 1), filled(15.5, 7, 0.4)], "pas de rail")
}

@Test func referenceNoRoute() {
    let state = IconState(slots: [.init(.absent), .init(.absent), .init(.absent)], tunnel: .off, noRoute: true)
    let shapes = BarsIcon.shapes(for: state)
    #expect(shapes.count == 5)
    #expect(Array(shapes.prefix(3)) == [4.5, 10, 15.5].map { IconShape.filledRect(CGRect(x: $0, y: 12, width: 4, height: 1.5), radius: 0.75, opacity: 0.3) })
    #expect(shapes[3] == .line(from: CGPoint(x: 8.5, y: 1.5), to: CGPoint(x: 15.5, y: 8.5), lineWidth: 1.6, dash: [], opacity: 1))
}

@Test func withoutScoreUsableInterfacesDrawAsSeventy() {
    // Avant F1 : aucune mesure, une interface utilisable compte pour 70 (hauteur 9).
    let state = IconState(slots: [.init(.ready), .init(.carrier)], tunnel: .up)
    let origins = BarsIcon.barOrigins(count: 2)
    #expect(Array(BarsIcon.shapes(for: state).prefix(2)) == [filled(origins[0], 9, 0.4), filled(origins[1], 9, 1)])
}

// MARK: - Wi-Fi partagé par l'iPhone (défaut D3 du 08/12)

@Test func aWifiThatMacOSCallsExpensiveIsAnIPhoneLink() {
    #expect(InterfaceKind.classify(displayName: "Wi-Fi", bsdName: "en0", ipv4: ["192.0.0.2"], wifiIsExpensive: true) == .iphone)
    #expect(InterfaceKind.classify(displayName: "Wi-Fi", bsdName: "en0", ipv4: ["192.168.0.20"]) == .wifi)
    // Le signal ne concerne que le Wi-Fi : un Ethernet reste un Ethernet.
    #expect(InterfaceKind.classify(displayName: "USB 10/100/1000 LAN", bsdName: "en5", ipv4: ["192.168.0.21"], wifiIsExpensive: true) == .ethernet)
    #expect(InterfaceKind.iphone.isMetered)
}

@Test func theCableComesBeforeTheSharedWifiOfTheSameIPhone() {
    let shared = InterfaceInfo(name: "en0", index: 5, displayName: "Wi-Fi", isUp: true, hasIPv4: true, kind: .iphone)
    let cable = InterfaceInfo(name: "en3", index: 16, displayName: "iPhone USB", isUp: true, hasIPv4: true, kind: .iphone)
    let dock = InterfaceInfo(name: "en7", index: 22, displayName: "USB 10/100/1000 LAN", isUp: true, hasIPv4: true, kind: .ethernet)
    #expect(shared.isSharedWifi)
    #expect(!cable.isSharedWifi)
    #expect(FallbackOrder.standard.sorted([shared, cable, dock]).map(\.index) == [22, 16, 5])
    #expect(FallbackOrder.standard.candidates([shared, cable], excluding: 5) == [16])
    // Un vrai Wi-Fi garde sa place, avant tout lien au forfait.
    let wifi = InterfaceInfo(name: "en0", index: 5, displayName: "Wi-Fi", isUp: true, hasIPv4: true, kind: .wifi)
    #expect(!wifi.isSharedWifi)
    #expect(FallbackOrder.standard.sorted([cable, wifi]).map(\.index) == [5, 16])
}
