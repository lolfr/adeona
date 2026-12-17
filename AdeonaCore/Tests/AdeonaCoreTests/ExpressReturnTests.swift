// SPDX-License-Identifier: AGPL-3.0-or-later
// Retour express (cadrage du 12/12) : quand mesurer en rafale.

import Foundation
import Testing
@testable import AdeonaCore

struct ExpressReturnTests {
    let wifi = InterfaceInfo(name: "en0", index: 5, displayName: "Wi-Fi", isUp: true, hasIPv4: true)
    let iphone = InterfaceInfo(name: "en3", index: 16, displayName: "iPhone USB", isUp: true, hasIPv4: true)
    let ethernet = InterfaceInfo(name: "en8", index: 22, displayName: "USB 10/100/1000 LAN", isUp: true, hasIPv4: true)
    /// Le partage Wi-Fi de l'iPhone : macOS le dit coûteux, classé « iPhone ».
    let sharedWifi = InterfaceInfo(name: "en0", index: 5, displayName: "Wi-Fi", isUp: true, hasIPv4: true, kind: .iphone)
    let router = InterfaceInfo(name: "en9", index: 30, displayName: "Routeur 5G", isUp: true, hasIPv4: true, kind: .mobileRouter)

    @Test func wifiBackWhileOnTheIphone() {
        #expect(ExpressReturn.candidate(appeared: [wifi], carrier: iphone, order: .standard, mode: .follow)?.index == 5)
    }

    @Test func ethernetBackWhileOnTheRouter() {
        #expect(ExpressReturn.candidate(appeared: [ethernet], carrier: router, order: .standard, mode: .follow)?.index == 22)
    }

    @Test func theBestRankedWinsWhenSeveralAppear() {
        #expect(ExpressReturn.candidate(appeared: [wifi, ethernet], carrier: iphone, order: .standard, mode: .follow)?.index == 22)
    }

    @Test func notWhenTheCarrierIsFree() {
        #expect(ExpressReturn.candidate(appeared: [ethernet], carrier: wifi, order: .standard, mode: .follow) == nil)
    }

    @Test func neverTowardsAPaidLink() {
        #expect(ExpressReturn.candidate(appeared: [sharedWifi], carrier: iphone, order: .standard, mode: .follow) == nil)
        #expect(ExpressReturn.candidate(appeared: [iphone], carrier: router, order: .standard, mode: .follow) == nil)
    }

    @Test func onlyInAutomaticMode() {
        for mode in [MonitorMode.manual, .locked] {
            #expect(ExpressReturn.candidate(appeared: [wifi], carrier: iphone, order: .standard, mode: mode) == nil)
        }
        #expect(ExpressReturn.candidate(appeared: [wifi], carrier: nil, order: .standard, mode: .follow) == nil)
    }

    @Test func notTowardsAnUnusableInterface() {
        let noAddress = InterfaceInfo(name: "en0", index: 5, displayName: "Wi-Fi", isUp: true, hasIPv4: false)
        #expect(ExpressReturn.candidate(appeared: [noAddress], carrier: iphone, order: .standard, mode: .follow) == nil)
    }

    /// Demande du 14/12 : le partage Wi-Fi de l'iPhone s'affiche « Wi-Fi iPhone », reste un Wi-Fi.
    @Test func theSharedWifiIsNamedForWhatItIs() {
        let named = sharedWifi.namedForWhatItIs
        #expect(named.displayName == "Wi-Fi iPhone")
        #expect(named.isSharedWifi && named.kind == .iphone)
        #expect(named.namedForWhatItIs.displayName == "Wi-Fi iPhone")
        #expect(wifi.namedForWhatItIs.displayName == "Wi-Fi")
        #expect(iphone.namedForWhatItIs.displayName == "iPhone USB")
    }

    /// Essai du 12/12 : une coupure entre deux tours ne doit pas laisser de tours d'avant.
    @Test func aVanishedInterfaceStartsAgainFromZero() {
        var board = Scoreboard()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        board.record(ProbeRound(at: t0, sent: 3, rttMs: [10, 11, 12]), for: 5)
        board.record(ProbeRound(at: t0.addingTimeInterval(30), sent: 3, rttMs: [10, 11, 12]), for: 5)
        #expect(board.trailingCleanRounds(for: 5) == 2)
        board.forget(5)
        #expect(board.trailingCleanRounds(for: 5) == 0)
    }
}
