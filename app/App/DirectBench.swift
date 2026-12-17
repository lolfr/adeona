// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — spike « ordre des services » dans le banc d'essai (cadrage trafic direct du 01/12,
// lot 1). Met un service réseau en tête de l'ordre de macOS, mesure ce qui se passe, et permet de
// revenir à l'ordre de départ. AUCUNE garde ici (ni pré-vol ni vérification) : c'est le geste brut,
// pour savoir quoi construire. Les mesures vont dans `direct-<horodatage>.csv`.
//
// ⚠️ Ce geste déplace les nouvelles connexions directes du Mac (nouvelle adresse source) et, hors du Wi-Fi de la
// maison, change les résolveurs DNS.

import Foundation
import AdeonaCore

@Observable
@MainActor
final class DirectBench {
    private(set) var services: [NetworkService] = []
    private(set) var busy = false
    private(set) var logURL: URL?
    /// Ordre trouvé au premier usage : celui que « Restaurer » remet. Gardé d'un lancement à l'autre
    /// tant qu'il n'a pas été restauré, pour ne pas rester sur un ordre d'essai après un plantage.
    private(set) var initialOrder: [String]? = UserDefaults.standard.stringArray(forKey: "serviceOrderBeforeBench")

    func refresh() {
        services = ServiceOrder.current()
    }

    func moveFirst(_ service: NetworkService, lister: InterfaceLister, journal: Journal) async {
        await change(to: ServiceOrder.order(services.map(\.id), withFirst: service.id),
                     action: "en_tete", target: service, lister: lister, journal: journal)
    }

    /// Sondes de la bascule gardée (gardées en vie : elles suivent les interfaces du système).
    @ObservationIgnored private let reach = NWReachProbe()
    /// Basculer aussi le tunnel, d'abord, dans la bascule gardée.
    var withTunnel = false
    /// Étape en cours de la bascule gardée, pour l'affichage.
    private(set) var phase: DirectPhase?

    /// Bascule GARDÉE du trafic direct (lot 2) : pré-vol, tunnel d'abord si demandé, ordre,
    /// vérification sous 20 s, retour arrière.
    func guarded(_ service: NetworkService, tunnel: TunnelController, lister: InterfaceLister,
                 journal: Journal, surveillance: TunnelSurveillance) async {
        guard !busy, let bsd = service.bsdName else { return }
        busy = true
        defer { busy = false; phase = nil }
        refresh()
        if initialOrder == nil {
            initialOrder = services.map(\.id)
            UserDefaults.standard.set(initialOrder, forKey: "serviceOrderBeforeBench")
        }
        lister.refresh()
        // Tunnel dans la même opération : seulement s'il est monté et pas déjà sur la cible.
        var move: DirectRequest.TunnelMove?
        if withTunnel, tunnel.isRunning, let target = lister.interfaces.first(where: { $0.name == bsd }) {
            let previous = await tunnel.refreshStatus()?.boundIfIndex ?? 0
            if previous != target.index { move = .init(target: target.index, previous: previous) }
        }
        let switcher = move == nil ? nil : DirectTunnelSwitcher(tunnel: tunnel, lister: lister, journal: journal, surveillance: surveillance)
        let guardian = DirectSwitching.makeGuard(reach: reach, tunnel: switcher, journal: journal)
        let started = Date()
        let report = await guardian.switchTo(DirectRequest(serviceID: service.id, interfaceName: bsd, tunnel: move)) { [weak self] in
            self?.phase = $0
        }
        lister.refresh()
        refresh()
        append([
            ISO8601DateFormatter.journal.string(from: started),
            String(Int64(started.timeIntervalSince1970 * 1000)),
            move == nil ? "garde" : "garde+tunnel", service.name, bsd, report.outcome == .committed ? "1" : "0",
            "", report.orderMs.map { String(format: "%.1f", $0) } ?? "",
            report.previousPrimary ?? "", lister.primaryInterfaceName ?? "",
            report.verifyMs.map { String(format: "%.0f", $0) } ?? "",
            "\(report.outcome.rawValue) : \(report.reason)".replacingOccurrences(of: ",", with: ";"),
        ])
    }

    func restore(lister: InterfaceLister, journal: Journal) async {
        guard let initialOrder else { return }
        let first = services.first { $0.id == initialOrder.first }
        await change(to: initialOrder, action: "restaurer", target: first, lister: lister, journal: journal)
        if ServiceOrder.current().map(\.id) == initialOrder {
            self.initialOrder = nil
            UserDefaults.standard.removeObject(forKey: "serviceOrderBeforeBench")
        }
    }

    private func change(to order: [String], action: String, target: NetworkService?, lister: InterfaceLister, journal: Journal) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        refresh()
        if initialOrder == nil {
            initialOrder = services.map(\.id)
            UserDefaults.standard.set(initialOrder, forKey: "serviceOrderBeforeBench")
        }
        lister.refresh()
        let before = lister.primaryInterfaceName
        let started = Date()
        var applied: ServiceOrder.Applied?
        var failure: String?
        do {
            applied = try ServiceOrder.apply(order)
        } catch {
            failure = error.localizedDescription
        }

        // Combien de temps avant que l'interface principale suive ? (20 s au plus.)
        var waitedMs: Double?
        if failure == nil, let wanted = target?.bsdName {
            let waitStart = Date()
            while Date().timeIntervalSince(waitStart) < 20 {
                lister.refresh()
                if lister.primaryInterfaceName == wanted {
                    waitedMs = Date().timeIntervalSince(waitStart) * 1000
                    break
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        lister.refresh()
        refresh()
        let after = lister.primaryInterfaceName
        let name = target?.name ?? "?"
        if let failure {
            journal.log("direct (spike) : \(action) \(name) — ÉCHEC : \(failure)")
        } else {
            journal.log(String(format: "direct (spike) : %@ %@ · autorisation %.0f ms · application %.0f ms · principale %@ → %@%@",
                               action, name, applied?.authorizationMs ?? 0, applied?.applyMs ?? 0, before ?? "?", after ?? "?",
                               waitedMs.map { String(format: " en %.0f ms", $0) } ?? (target?.bsdName == nil ? "" : " (pas suivie en 20 s)")))
        }
        append([
            ISO8601DateFormatter.journal.string(from: started),
            String(Int64(started.timeIntervalSince1970 * 1000)),
            action, name, target?.bsdName ?? "", failure == nil ? "1" : "0",
            applied.map { String(format: "%.1f", $0.authorizationMs) } ?? "",
            applied.map { String(format: "%.1f", $0.applyMs) } ?? "",
            before ?? "", after ?? "",
            waitedMs.map { String(format: "%.0f", $0) } ?? "",
            (failure ?? "").replacingOccurrences(of: ",", with: ";"),
        ])
    }

    private func append(_ fields: [String]) {
        let url: URL
        if let logURL {
            url = logURL
        } else {
            let stamp = ISO8601DateFormatter.fileStamp.string(from: Date())
            url = SwitchProtocolRunner.outputDirectory.appendingPathComponent("direct-\(stamp).csv")
            try? "ts_utc,epoch_ms,action,service,bsd,ok,auth_ms,apply_ms,primary_before,primary_after,primary_wait_ms,error\n"
                .write(to: url, atomically: true, encoding: .utf8)
            logURL = url
        }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data((fields.joined(separator: ",") + "\n").utf8))
        }
    }
}
