// SPDX-License-Identifier: AGPL-3.0-or-later
// Relais de la surveillance app fermée (cadrage du 06/12) : qui a la main, avec quels réglages.

import Foundation
import Testing
@testable import AdeonaCore

private let follow = RelaySettings(mode: .follow, order: FallbackOrder(kinds: [.wifi, .ethernet]),
                                   mobile: MobileSubnets(text: "10.0.0.0/8"))

@Test func theAppKeepsTheHandWhileItBeats() {
    var policy = RelayPolicy(startedAt: 100)
    #expect(!policy.extensionInCharge(at: 100))
    #expect(!policy.extensionInCharge(at: 129.9))
    policy.heartbeat(follow, at: 125)
    #expect(!policy.extensionInCharge(at: 154.9))
}

@Test func thirtySecondsOfSilenceHandOverToTheExtension() {
    var policy = RelayPolicy(startedAt: 100)
    policy.heartbeat(follow, at: 110)
    #expect(policy.extensionInCharge(at: 140))
    #expect(policy.extensionInCharge(at: 5000))
}

@Test func theFirstHeartbeatTakesTheHandBack() {
    var policy = RelayPolicy(startedAt: 0)
    #expect(policy.extensionInCharge(at: 60))
    policy.heartbeat(follow, at: 60)
    #expect(!policy.extensionInCharge(at: 60))
    #expect(!policy.extensionInCharge(at: 89))
}

@Test func anAppThatNeverBeatLeavesTheCautiousDefaults() {
    let policy = RelayPolicy(startedAt: 0)
    #expect(policy.extensionInCharge(at: 30))
    #expect(policy.mode == .manual)
    #expect(policy.order == .standard)
    #expect(policy.mobile == .standard)
}

@Test func settingsComeFromTheLastHeartbeat() {
    var policy = RelayPolicy(startedAt: 0)
    policy.heartbeat(follow, at: 1)
    #expect(policy.mode == .follow)
    #expect(policy.order.kinds == [.wifi, .ethernet])
    #expect(policy.mobile.contains("10.1.2.3"))
    // Un battement sans réglages (illisibles) garde les derniers connus.
    policy.heartbeat(nil, at: 2)
    #expect(policy.mode == .follow)
    var locked = follow
    locked.mode = MonitorMode.locked.rawValue
    policy.heartbeat(locked, at: 3)
    #expect(policy.mode == .locked)
}

@Test func anUnknownModeMeansNoFallback() {
    var settings = follow
    settings.mode = "quelque-chose-de-plus-recent"
    #expect(settings.monitorMode == .manual)
}

@Test func settingsSurviveTheJsonRoundTrip() throws {
    let data = try JSONEncoder().encode(follow)
    #expect(try JSONDecoder().decode(RelaySettings.self, from: data) == follow)
}

@Test func theRelayLogIsBoundedAndCountsWhatItDrops() {
    var log = RelayLog()
    for index in 0..<(RelayLog.limit + 5) {
        log.append(AppEvent(date: Date(timeIntervalSince1970: Double(index)), kind: .outage, severity: .bad, text: "\(index)"))
    }
    #expect(log.events.count == RelayLog.limit)
    let drained = log.drain()
    #expect(drained.dropped == 5)
    #expect(drained.events.first?.text == "5")
    #expect(log.events.isEmpty)
    #expect(log.drain().dropped == 0)
}
