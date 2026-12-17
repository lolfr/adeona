// SPDX-License-Identifier: AGPL-3.0-or-later
// Tests du test de débit, lot 1 (cadrage du 12/12) : plan selon le lien, calcul du débit, textes,
// dépôt SQLite (table `speedtest`, dernier test par service, rétention).

import Foundation
import Testing
@testable import AdeonaCore

private let t0 = Date(timeIntervalSince1970: 1_796_551_200)

private func result(_ service: String, _ seconds: TimeInterval, kind: InterfaceKind = .wifi, down: Double? = 300, up: Double? = 40) -> SpeedtestResult {
    SpeedtestResult(at: t0.addingTimeInterval(seconds), service: service, kind: kind, nature: .publicInternet,
                    downMbps: down, upMbps: up, downBytes: 300_000_000, upBytes: 40_000_000,
                    idleRttMs: 12, loadedRttMs: 85, failure: nil)
}

@Test func meteredLinksGetTheSmallPlan() {
    #expect(SpeedtestPlan.isMetered(.iphone) && SpeedtestPlan.isMetered(.mobileRouter))
    #expect(!SpeedtestPlan.isMetered(.wifi) && !SpeedtestPlan.isMetered(.ethernet))
    #expect(SpeedtestPlan.for(.iphone).capBytes == 200_000_000)
    #expect(SpeedtestPlan.for(.wifi) == .standard)
    // Une requête ne dépasse jamais le plafond d'un sens.
    for plan in [SpeedtestPlan.standard, .metered] { #expect(plan.requestBytes <= plan.capBytes) }
}

@Test func throughputIgnoresTheWarmup() {
    var meter = SpeedtestMeter()
    // 1 Mo pendant la première seconde, puis 10 Mo par seconde pendant 7 s.
    meter.note(at: 0.5, total: 500_000)
    meter.note(at: 1.0, total: 1_000_000)
    for second in 2...8 { meter.note(at: TimeInterval(second), total: 1_000_000 + (second - 1) * 10_000_000) }
    let mbps = meter.mbps(warmup: 1)!
    #expect(abs(mbps - 80) < 0.001)   // 70 Mo en 7 s = 80 Mbit/s
    #expect(meter.total == 71_000_000)
}

@Test func aShortCappedRunKeepsTheWholeRun() {
    var meter = SpeedtestMeter()
    // Plafond atteint en 0,8 s : la montée en charge ne peut pas être écartée, on garde tout.
    meter.note(at: 0.4, total: 10_000_000)
    meter.note(at: 0.8, total: 25_000_000)
    #expect(abs(meter.mbps(warmup: 1)! - 250) < 0.001)
}

@Test func nothingMeasuredMeansNoRate() {
    #expect(SpeedtestMeter().mbps(warmup: 1) == nil)
    var tiny = SpeedtestMeter()
    tiny.note(at: 0.2, total: 1_000)
    #expect(tiny.mbps(warmup: 1) == nil)   // moins d'une demi-seconde
    var stalled = SpeedtestMeter()
    stalled.note(at: 1, total: 0)
    stalled.note(at: 8, total: 0)
    #expect(stalled.mbps(warmup: 1) == nil)   // aucun octet : pas de débit, jamais « 0 »
}

@Test func meterIgnoresPointsGoingBackwards() {
    var meter = SpeedtestMeter()
    meter.note(at: 2, total: 100)
    meter.note(at: 1, total: 200)
    meter.note(at: 3, total: 50)
    #expect(meter.points.count == 1)
}

@Test func textsSayDirectionWithArrows() {
    let r = result("Wi-Fi", 0)
    #expect(SpeedtestText.summary(r) == "↓ 300 Mbit/s · ↑ 40 Mbit/s · RTT 12 → 85 ms en charge")
    #expect(SpeedtestText.rate(4.25) == "4,2 Mbit/s" || SpeedtestText.rate(4.25) == "4,3 Mbit/s")
    #expect(SpeedtestText.rate(nil) == "—")
    #expect(SpeedtestText.consumed(r) == "340 Mo consommés")
    #expect(SpeedtestText.meteredWarning(service: "iPhone USB", plan: .metered).contains("400 Mo"))
    let failed = result("iPhone USB", 0, kind: .iphone, down: nil, up: nil)
    #expect(SpeedtestText.summary(failed).hasPrefix("↓ — · ↑ —"))
}

@Test func storeKeepsSpeedtestsAndTheLatestPerService() throws {
    let store = try StatsStore(path: ":memory:")
    try store.insert(result("Wi-Fi", 0, down: 100))
    try store.insert(result("Wi-Fi", 600, down: 200))
    try store.insert(result("iPhone USB", 300, kind: .iphone, down: nil, up: 12))
    let all = try store.speedtests(from: t0, to: t0.addingTimeInterval(3600))
    #expect(all.map(\.downMbps) == [200, nil, 100])   // le plus récent d'abord
    #expect(all[1].kind == .iphone && all[1].upMbps == 12 && all[1].idleRttMs == 12)
    let latest = try store.latestSpeedtests()
    #expect(latest.count == 2)
    #expect(latest.first { $0.service == "Wi-Fi" }?.downMbps == 200)
}

@Test func speedtestsFollowTheEventsRetention() throws {
    let store = try StatsStore(path: ":memory:")
    try store.insert(result("Wi-Fi", 0))
    try store.insert(result("Wi-Fi", 200 * 86400))
    let now = t0.addingTimeInterval(400 * 86400)
    try store.maintain(now: now)
    let kept = try store.speedtests(from: Date(timeIntervalSince1970: 0), to: now)
    #expect(kept.count == 1)   // le test d'il y a 400 jours est parti, celui d'il y a 200 jours reste
}


// MARK: - Serveurs et découverte Netflix (lots 1b et 2)

@Test func targetsBuildTheirRequests() {
    #expect(SpeedtestTarget.cloudflare.downPath(bytes: 1000) == "/__down?bytes=1000")
    let hub = SpeedtestTarget.hub(.init(host: "198.51.100.1", port: 5201))
    #expect(hub.downPath(bytes: 1000) == "/__down?bytes=1000")
    #expect(hub.host == "198.51.100.1" && hub.port == 5201 && !hub.tls)
    #expect(hub.upPath == "/__up")
    let netflix = SpeedtestTarget(host: "cache.example", port: 443, tls: true, style: .netflixRange(path: "/speedtest", query: "c=fr&t=abc"))
    #expect(netflix.downPath(bytes: 1_048_576) == "/speedtest/range/0-1048575?c=fr&t=abc")
    #expect(netflix.upPath == nil && !netflix.supportsUpload)
}

// Formes relevées le 12/12 sur fast.com, valeurs remplacées.
@Test func fastDiscoveryReadsPageScriptAndApi() {
    let page = #"<html><head><script src="/app-0bffe1.js"></script></head></html>"#
    #expect(FastDiscovery.scriptPath(inPage: page) == "/app-0bffe1.js")
    let script = #"var a={apiEndpoint:"api.fast.com/netflix/speedtest/v2",token:"QUJDREVGR0g",urlCount:5};"#
    #expect(FastDiscovery.token(inScript: script) == "QUJDREVGR0g")
    #expect(FastDiscovery.apiPath(token: "QUJDREVGR0g") == "/netflix/speedtest/v2?https=true&token=QUJDREVGR0g&urlCount=5")
    let api = #"""
    {"client":{"ip":"192.0.2.1","asn":"64500","isp":"Exemple","location":{"city":"Paris","country":"FR"}},
     "targets":[{"name":"x","url":"https://ipv4-c001-nce001-exemple-isp.1.oca.nflxvideo.net/speedtest?c=fr&n=64500&v=2&e=1&t=ZZ","location":{"city":"CAGNES-SUR-MER","country":"FR"}},
                {"name":"y","url":"https://ipv4-c002-cdg001-ix.1.oca.nflxvideo.net/speedtest?c=fr&n=64500","location":{"city":"Paris","country":"FR"}},
                {"name":"z","url":"http://pas-en-https.example/speedtest"}]}
    """#
    let targets = FastDiscovery.targets(inResponse: Data(api.utf8))
    #expect(targets.count == 2)   // l'adresse en http simple est écartée
    #expect(targets[0].host == "ipv4-c001-nce001-exemple-isp.1.oca.nflxvideo.net" && targets[0].port == 443 && targets[0].tls)
    #expect(targets[0].location == "Cagnes-Sur-Mer")
    #expect(targets[0].downPath(bytes: 10) == "/speedtest/range/0-9?c=fr&n=64500&v=2&e=1&t=ZZ")
}

@Test func fastDiscoveryFailsQuietlyOnAChangedPage() {
    #expect(FastDiscovery.scriptPath(inPage: "<html>nouvelle page</html>") == nil)
    #expect(FastDiscovery.token(inScript: "var a={};") == nil)
    #expect(FastDiscovery.targets(inResponse: Data("pas du json".utf8)).isEmpty)
}

@Test func netflixAndTunnelTexts() {
    var r = result("Wi-Fi", 0, down: 420, up: nil)
    r.nature = .netflix
    #expect(SpeedtestText.summary(r).hasPrefix("↓ 420 Mbit/s · RTT"))   // pas de « ↑ — » pour Netflix
    var t = result("Wi-Fi", 0, down: 480, up: 200)
    t.nature = .tunnelPath
    #expect(SpeedtestText.summary(t, hubCeilingMbps: 500).hasPrefix("↓ 480 Mbit/s (plafond du hub) · ↑ 200 Mbit/s"))
    #expect(!SpeedtestText.summary(t).contains("plafond"))              // plafond inconnu : rien à dire
    t.downMbps = 120
    #expect(!SpeedtestText.summary(t, hubCeilingMbps: 500).contains("plafond"))
    #expect(SpeedtestNature.tunnelPath.meaning(hubCeilingMbps: 500) == "jusqu'au hub par le tunnel (plafond du hub : 500 Mbit/s)")
    #expect(SpeedtestNature.tunnelPath.meaning() == "jusqu'au hub par le tunnel")
}
