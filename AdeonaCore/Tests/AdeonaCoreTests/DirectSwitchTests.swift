// SPDX-License-Identifier: AGPL-3.0-or-later
// Tests de la bascule gardée du trafic direct (cadrage du 01/12, lot 2) : sondes factices, aucun
// accès au réseau ni aux préférences de macOS.

import Testing
@testable import AdeonaCore

/// Internet répond-il par une interface donnée (`nil` = route ordinaire) ?
@MainActor
final class FakeReach: ReachabilityProbing {
    /// Interfaces par lesquelles une cible répond ; la clé "" vaut pour la route ordinaire.
    var answering: Set<String>
    var calls: [(String, String?)] = []
    init(answering: Set<String>) { self.answering = answering }
    func reach(_ target: PublicTarget, through interfaceName: String?, timeout: Duration) async -> Double? {
        calls.append((target.host, interfaceName))
        return answering.contains(interfaceName ?? "") ? 42 : nil
    }
}

/// Ordre des services : l'interface principale est celle du premier service, sauf si `primaryStuck`.
@MainActor
final class FakeServices: ServiceOrdering {
    var order: [String]
    let interfaces: [String: String]
    var applyErrors: [String?] = []     // une entrée par appel à apply, nil = réussite
    var primaryStuck: String?           // l'interface principale ne suit pas l'ordre
    var applied: [[String]] = []
    init(order: [String], interfaces: [String: String]) {
        self.order = order
        self.interfaces = interfaces
    }
    func currentOrder() async -> [String] { order }
    func primaryInterface() async -> String? { primaryStuck ?? order.first.flatMap { interfaces[$0] } }
    func apply(_ order: [String]) async -> String? {
        let error = applied.count < applyErrors.count ? applyErrors[applied.count] : nil
        applied.append(order)
        if error == nil { self.order = order }
        return error
    }
}

@MainActor
final class FakePending: PendingOrderStoring {
    var stored: [String]?
    var saves = 0
    func save(_ order: [String]) { stored = order; saves += 1 }
    func load() -> [String]? { stored }
    func clear() { stored = nil }
}

@MainActor
struct DirectSwitchTests {
    let wifi = "svc-wifi", phone = "svc-iphone", dock = "svc-dock"
    var interfaces: [String: String] { [wifi: "en0", phone: "en3", dock: "en2"] }
    /// Budget court : les échecs de vérification ne font pas attendre 20 s.
    let quick = DirectConfig(targets: [PublicTarget(host: "a.example", port: 443), PublicTarget(host: "b.example", port: 443)],
                             probeTimeout: .milliseconds(10), verifyBudget: .milliseconds(60), verifyPoll: .milliseconds(10))

    struct Rig {
        let guardian: DirectSwitchGuard
        let reach: FakeReach
        let services: FakeServices
        let pending: FakePending
        let tunnel: FakeSwitcher
    }

    func rig(answering: Set<String>) -> Rig {
        let reach = FakeReach(answering: answering)
        let services = FakeServices(order: [wifi, phone, dock], interfaces: interfaces)
        let pending = FakePending()
        let tunnel = FakeSwitcher()
        return Rig(guardian: DirectSwitchGuard(reach: reach, services: services, pending: pending, tunnel: tunnel, config: quick),
                   reach: reach, services: services, pending: pending, tunnel: tunnel)
    }

    @Test func orderMovesOneServiceFirst() {
        #expect(DirectSwitchGuard.order(["a", "b", "c"], withFirst: "c") == ["c", "a", "b"])
        #expect(DirectSwitchGuard.order(["a", "b", "c"], withFirst: "a") == ["a", "b", "c"])
        #expect(DirectSwitchGuard.order(["a", "b"], withFirst: "absent") == ["a", "b"])
    }

    @Test func committedWhenPrimaryFollowsAndInternetAnswers() async {
        let r = rig(answering: ["en3", ""])
        var phases: [DirectPhase] = []
        let report = await r.guardian.switchTo(DirectRequest(serviceID: phone, interfaceName: "en3")) { phases.append($0) }
        #expect(report.outcome == .committed)
        #expect(report.previousPrimary == "en0")
        #expect(r.services.order == [phone, wifi, dock], "l'iPhone en tête, les autres dans leur ordre")
        #expect(phases == [.preflight, .order, .verify])
        #expect(r.pending.stored == nil, "ordre précédent effacé une fois la bascule vérifiée")
        #expect(r.pending.saves == 1, "… après avoir été noté avant l'écriture")
        #expect(!report.tunnelMoved)
        #expect(r.tunnel.calls.isEmpty)
    }

    @Test func refusedAtPreflightChangesNothing() async {
        let r = rig(answering: [""])   // Internet répond, mais pas par l'iPhone
        let report = await r.guardian.switchTo(DirectRequest(serviceID: phone, interfaceName: "en3"))
        #expect(report.outcome == .refused)
        #expect(report.reason.contains("en3"))
        #expect(r.services.applied.isEmpty)
        #expect(r.pending.saves == 0)
        #expect(r.reach.calls.count == 2, "les deux cibles ont été essayées par l'interface visée")
        #expect(r.reach.calls.allSatisfy { $0.1 == "en3" })
    }

    @Test func oneAnsweringTargetIsEnough() async {
        let r = rig(answering: ["en3", ""])
        _ = await r.guardian.switchTo(DirectRequest(serviceID: phone, interfaceName: "en3"))
        #expect(r.reach.calls.first?.0 == "a.example")
        #expect(r.reach.calls.filter { $0.1 == "en3" }.count == 1, "la première réponse suffit (T3)")
    }

    @Test func tunnelMovesFirstWhenAsked() async {
        let r = rig(answering: ["en3", ""])
        r.tunnel.outcomes[16] = .committed
        var phases: [DirectPhase] = []
        let request = DirectRequest(serviceID: phone, interfaceName: "en3", tunnel: .init(target: 16, previous: 5))
        let report = await r.guardian.switchTo(request) { phases.append($0) }
        #expect(report.outcome == .committed)
        #expect(report.tunnelMoved)
        #expect(report.tunnelRestored == nil)
        #expect(phases == [.preflight, .tunnel, .order, .verify])
        #expect(r.tunnel.calls.map(\.0) == [16])
    }

    @Test func tunnelRefusalStopsBeforeTouchingTheOrder() async {
        let r = rig(answering: ["en3", ""])
        r.tunnel.outcomes[16] = .rolledBack
        let report = await r.guardian.switchTo(DirectRequest(serviceID: phone, interfaceName: "en3", tunnel: .init(target: 16, previous: 5)))
        #expect(report.outcome == .tunnelRefused)
        #expect(r.services.applied.isEmpty)
        #expect(!report.tunnelMoved)
    }

    @Test func orderWriteRefusedRestoresTheTunnel() async {
        let r = rig(answering: ["en3", ""])
        r.tunnel.outcomes[16] = .committed
        r.tunnel.outcomes[5] = .committed
        r.services.applyErrors = ["autorisation refusée"]
        let report = await r.guardian.switchTo(DirectRequest(serviceID: phone, interfaceName: "en3", tunnel: .init(target: 16, previous: 5)))
        #expect(report.outcome == .orderFailed)
        #expect(report.reason.contains("autorisation refusée"))
        #expect(r.services.order == [wifi, phone, dock], "l'ordre n'a pas changé")
        #expect(r.pending.stored == nil)
        #expect(report.tunnelRestored == true, "le tunnel revient sur son interface d'avant")
        #expect(r.tunnel.calls.map(\.0) == [16, 5])
    }

    @Test func rollsBackWhenInternetDoesNotAnswer() async {
        let r = rig(answering: ["en3"])   // le pré-vol passe, la route ordinaire ne répond pas
        var phases: [DirectPhase] = []
        let report = await r.guardian.switchTo(DirectRequest(serviceID: phone, interfaceName: "en3")) { phases.append($0) }
        #expect(report.outcome == .rolledBack)
        #expect(report.reason.contains("route ordinaire"))
        #expect(r.services.order == [wifi, phone, dock], "ordre précédent rétabli")
        #expect(r.services.applied.count == 2)
        #expect(phases == [.preflight, .order, .verify, .rollback])
        #expect(r.pending.stored == nil)
    }

    @Test func rollsBackWhenPrimaryDoesNotFollow() async {
        let r = rig(answering: ["en3", ""])
        r.services.primaryStuck = "en0"
        let report = await r.guardian.switchTo(DirectRequest(serviceID: phone, interfaceName: "en3"))
        #expect(report.outcome == .rolledBack)
        #expect(report.reason.contains("interface principale"))
    }

    @Test func rollbackAlsoBringsTheTunnelBack() async {
        let r = rig(answering: ["en3"])
        r.tunnel.outcomes[16] = .committed
        r.tunnel.outcomes[5] = .committed
        let report = await r.guardian.switchTo(DirectRequest(serviceID: phone, interfaceName: "en3", tunnel: .init(target: 16, previous: 5)))
        #expect(report.outcome == .rolledBack)
        #expect(report.tunnelMoved)
        #expect(report.tunnelRestored == true, "tout revient en arrière, tunnel compris")
    }

    @Test func stuckKeepsThePreviousOrderForNextLaunch() async {
        let r = rig(answering: ["en3"])
        r.services.applyErrors = [nil, "préférences verrouillées"]   // l'écriture passe, le retour échoue
        let report = await r.guardian.switchTo(DirectRequest(serviceID: phone, interfaceName: "en3"))
        #expect(report.outcome == .stuck)
        #expect(r.services.order == [phone, wifi, dock], "resté sur l'ordre d'essai")
        #expect(r.pending.stored == [wifi, phone, dock], "l'ordre précédent reste noté")

        // Au lancement suivant : restauré.
        let recovered = await r.guardian.recoverInterrupted()
        #expect(recovered == .success([wifi, phone, dock]))
        #expect(r.services.order == [wifi, phone, dock])
        #expect(r.pending.stored == nil)
    }

    @Test func recoveryDoesNothingWithoutAPendingOrder() async {
        let r = rig(answering: [])
        #expect(await r.guardian.recoverInterrupted() == .success(nil))
        #expect(r.services.applied.isEmpty)
    }

    @Test func unknownServiceIsRefusedWithoutWriting() async {
        let r = rig(answering: ["en9", ""])
        let report = await r.guardian.switchTo(DirectRequest(serviceID: "svc-inconnu", interfaceName: "en9"))
        #expect(report.outcome == .orderFailed)
        #expect(r.services.applied.isEmpty)
    }
}
