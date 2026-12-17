// SPDX-License-Identifier: AGPL-3.0-or-later
// Tests de la reconnaissance du réseau de la maison (CDC §7.4) : observations datées à la main.

import Foundation
import Testing
@testable import AdeonaCore

private let wifi = HomeCandidate(ifName: "en0", ifIndex: 5, ipv4: "192.168.0.20")
private let wifiOtherAddress = HomeCandidate(ifName: "en0", ifIndex: 5, ipv4: "192.168.0.21")
private let iphone = HomeCandidate(ifName: "en3", ifIndex: 16, ipv4: "192.0.0.2")
private let elsewhere = HomeCandidate(ifName: "en0", ifIndex: 5, ipv4: "192.168.1.13")
private let t0 = Date(timeIntervalSince1970: 1_000_000)
private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }

/// Amène le détecteur à « split retiré » par en0 (preuve à t0, retrait à t0 + 5 s).
private func recognized() -> HomeDetector {
    var detector = HomeDetector(subnet: "192.168.0.0/24")
    _ = detector.observe([iphone, wifi], now: at(0))
    _ = detector.proofResult(true, for: wifi, detail: "", now: at(0.3))
    _ = detector.tick(now: at(5.3))
    return detector
}

@Test func subnetMatching() {
    #expect(HomeDetector.ipv4("192.168.0.20", isIn: "192.168.0.0/24"))
    #expect(!HomeDetector.ipv4("192.168.1.13", isIn: "192.168.0.0/24"))
    #expect(!HomeDetector.ipv4("192.0.0.2", isIn: "192.168.0.0/24"))
    #expect(!HomeDetector.ipv4("pas une adresse", isIn: "192.168.0.0/24"))
}

@Test func startsThroughHubAndProvesTheHomeInterface() {
    var detector = HomeDetector(subnet: "192.168.0.0/24")
    #expect(detector.splitOn)
    let actions = detector.observe([iphone, wifi], now: at(0))
    #expect(actions == [.prove(wifi)])
    #expect(detector.splitOn)
}

@Test func noCandidateMeansNoProofAndStaysOnHub() {
    var detector = HomeDetector(subnet: "192.168.0.0/24")
    #expect(detector.observe([iphone, elsewhere], now: at(0)).isEmpty)
    #expect(detector.tick(now: at(100)).isEmpty)
    #expect(detector.splitOn)
}

@Test func withdrawsOnlyAfterProofThenStability() {
    var detector = HomeDetector(subnet: "192.168.0.0/24")
    _ = detector.observe([wifi], now: at(0))
    #expect(detector.tick(now: at(10)).isEmpty, "pas de retrait sans preuve")
    _ = detector.proofResult(true, for: wifi, detail: "", now: at(10.2))
    #expect(detector.tick(now: at(14)).isEmpty, "4 s après la preuve : trop tôt")
    #expect(detector.splitOn)
    let actions = detector.tick(now: at(15.2))
    #expect(actions.count == 1)
    guard case .setSplit(false, let reason) = actions.first else { Issue.record("retrait attendu"); return }
    #expect(reason.contains("en0"))
    #expect(!detector.splitOn)
}

@Test func failedProofNeverWithdraws() {
    var detector = HomeDetector(subnet: "192.168.0.0/24")
    _ = detector.observe([wifi], now: at(0))
    #expect(detector.proofResult(false, for: wifi, detail: "timeout", now: at(2)).isEmpty, "déjà par le hub : rien à rétablir")
    #expect(detector.tick(now: at(30)).isEmpty)
    #expect(detector.splitOn)
}

@Test func losingTheInterfaceRestoresImmediately() {
    var detector = recognized()
    #expect(!detector.splitOn)
    let actions = detector.observe([iphone], now: at(20))
    #expect(actions.count == 1)
    guard case .setSplit(true, _) = actions.first else { Issue.record("rétablissement attendu"); return }
    #expect(detector.splitOn)
}

@Test func changedCandidateRestoresThenReproves() {
    var detector = recognized()
    let actions = detector.observe([wifiOtherAddress], now: at(20))
    #expect(actions.count == 2)
    guard case .setSplit(true, _) = actions.first else { Issue.record("rétablissement d'abord"); return }
    #expect(actions.last == .prove(wifiOtherAddress))
}

@Test func failedRecheckRestoresImmediately() {
    var detector = recognized()
    let recheck = detector.tick(now: at(60.3))
    #expect(recheck == [.prove(wifi)], "contrôle périodique à 60 s")
    let actions = detector.proofResult(false, for: wifi, detail: "certificat refusé", now: at(61))
    #expect(actions.count == 1)
    guard case .setSplit(true, let reason) = actions.first else { Issue.record("rétablissement attendu"); return }
    #expect(reason.contains("certificat refusé"))
}

/// 02/12 : Mac occupé à compiler, la preuve dépasse 2 s ; elle est retentée avant de rétablir le hub.
@Test func oneTimeoutIsRetriedBeforeRestoring() {
    var detector = recognized()
    _ = detector.tick(now: at(60.3))
    let first = detector.proofResult(false, for: wifi, detail: "délai de 2 s dépassé", inconclusive: true, now: at(62.3))
    #expect(first == [.prove(wifi)])
    #expect(!detector.splitOn, "un dépassement isolé ne rétablit pas le hub")
    #expect(detector.tick(now: at(63)).isEmpty, "preuve en cours : pas de doublon")
    #expect(detector.proofResult(true, for: wifi, detail: "", now: at(63.1)).isEmpty)
    #expect(!detector.splitOn)
}

@Test func twoTimeoutsInARowRestore() {
    var detector = recognized()
    _ = detector.tick(now: at(60.3))
    _ = detector.proofResult(false, for: wifi, detail: "délai de 2 s dépassé", inconclusive: true, now: at(62.3))
    let second = detector.proofResult(false, for: wifi, detail: "délai de 2 s dépassé", inconclusive: true, now: at(64.3))
    guard case .setSplit(true, let reason) = second.first else { Issue.record("rétablissement attendu"); return }
    #expect(reason.contains("délai"))
    #expect(detector.splitOn)
}

@Test func theToleranceComesBackAfterASuccess() {
    var detector = recognized()
    _ = detector.proofResult(false, for: wifi, detail: "délai", inconclusive: true, now: at(62))
    _ = detector.proofResult(true, for: wifi, detail: "", now: at(62.1))
    #expect(detector.proofResult(false, for: wifi, detail: "délai", inconclusive: true, now: at(130)) == [.prove(wifi)])
    #expect(!detector.splitOn)
}

@Test func aFrankFailureAfterATimeoutRestores() {
    var detector = recognized()
    _ = detector.proofResult(false, for: wifi, detail: "délai", inconclusive: true, now: at(62))
    let actions = detector.proofResult(false, for: wifi, detail: "certificat refusé", now: at(62.2))
    guard case .setSplit(true, _) = actions.first else { Issue.record("rétablissement attendu"); return }
}

@Test func timeoutWhileThroughHubIsNotRetried() {
    var detector = HomeDetector(subnet: "192.168.0.0/24")
    _ = detector.observe([wifi], now: at(0))
    #expect(detector.proofResult(false, for: wifi, detail: "délai", inconclusive: true, now: at(2)).isEmpty)
    #expect(detector.splitOn)
}

@Test func pathEventRechecksWithoutDuplicateProofs() {
    var detector = recognized()
    #expect(detector.observe([iphone, wifi], now: at(10)) == [.prove(wifi)])
    #expect(detector.observe([wifi, iphone], now: at(10.5)).isEmpty, "une preuve déjà en cours")
    #expect(!detector.splitOn, "même candidate : pas de rétablissement")
}

@Test func staleProofResultIsIgnored() {
    var detector = HomeDetector(subnet: "192.168.0.0/24")
    _ = detector.observe([wifi], now: at(0))
    _ = detector.observe([wifiOtherAddress], now: at(1))
    #expect(detector.proofResult(true, for: wifi, detail: "", now: at(1.2)).isEmpty)
    #expect(detector.tick(now: at(10)).isEmpty, "preuve d'une ancienne candidate : pas de retrait")
}

@Test func applyFailureFallsBackToHub() {
    var detector = recognized()
    detector.applyFailed(now: at(6))
    #expect(detector.splitOn)
    #expect(detector.tick(now: at(6.5)) == [.prove(wifi)], "repart de zéro : nouvelle preuve, sans attendre un événement de chemin")
    #expect(detector.tick(now: at(30)).isEmpty, "pas de retrait sans cette nouvelle preuve")
}
