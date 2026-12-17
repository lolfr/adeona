// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — spike zéro. Déroulé automatique du protocole §13.3 :
// épingler A, attendre, épingler B, attendre, dix cycles ; chaque bascule horodatée dans un CSV
// que scripts/analyze.py croise avec le ping et le heartbeat SSH.

import Foundation
import AdeonaCore

@Observable
@MainActor
final class SwitchProtocolRunner {
    var interfaceA: NetInterface?
    var interfaceB: NetInterface?
    var dwellSeconds: Double = 30
    var cycles: Int = 10
    /// Bascule gardée (pré-vol, vérification, retour arrière — CDC §7.1) ; sinon épinglage brut, comme au spike.
    var guarded = true
    /// Délai avant de relever l'état du tunnel après une bascule (handshake, octets reçus).
    var statusProbeDelaySeconds: Double = 3

    private(set) var isRunning = false
    private(set) var progress: String = "prêt"
    private(set) var outputURL: URL?

    private var task: Task<Void, Never>?

    static let outputDirectory: URL = {
        let logs = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/AdeonaSpike", isDirectory: true)
        try? FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        return logs
    }()

    /// Les cinq dernières colonnes ne sont remplies que pour une bascule gardée ; `epoch_ms` est
    /// alors l'heure de la commande d'épinglage, pas celle de la fin de la vérification.
    static let csvHeader = "ts_utc,epoch_ms,event,cycle,if_index,if_name,ok,provider_ms,roundtrip_ms,handshake_age_s,rx_bytes,tx_bytes,endpoint,detail,preflight_ms,verify_ms,rollback_ms,outcome,reason"

    func start(tunnel: TunnelController, journal: Journal, surveillance: TunnelSurveillance? = nil) {
        guard !isRunning, let a = interfaceA, let b = interfaceB, a.index != b.index else {
            journal.log("protocole: choisir deux interfaces distinctes")
            return
        }
        isRunning = true
        let stamp = ISO8601DateFormatter.fileStamp.string(from: Date())
        let url = Self.outputDirectory.appendingPathComponent("switches-\(stamp).csv")
        outputURL = url
        try? (Self.csvHeader + "\n").write(to: url, atomically: true, encoding: .utf8)
        journal.log("protocole: début · A=\(a.name) B=\(b.name) · \(cycles) cycles · \(Int(dwellSeconds)) s · \(guarded ? "bascule gardée" : "épinglage brut") · \(url.path)")

        task = Task { [weak self] in
            guard let self else { return }
            defer {
                self.isRunning = false
                self.progress = "terminé"
                journal.log("protocole: fin · \(url.lastPathComponent)")
            }
            await self.record(event: "start", cycle: 0, interface: nil, result: nil, detail: "A=\(a.name)(\(a.index)) B=\(b.name)(\(b.index)) dwell=\(self.dwellSeconds)s cycles=\(self.cycles)", tunnel: tunnel)
            for cycle in 1...self.cycles {
                for (phase, target) in [("A", a), ("B", b)] {
                    if Task.isCancelled { await self.record(event: "cancelled", cycle: cycle, interface: nil, result: nil, detail: "", tunnel: tunnel); return }
                    self.progress = "cycle \(cycle)/\(self.cycles) · \(phase) = \(target.name)"
                    if self.guarded {
                        let report = await GuardedSwitch.run(to: target, tunnel: tunnel, journal: journal, surveillance: surveillance)
                        await self.record(event: "pin", cycle: cycle, interface: target, result: nil, detail: phase, tunnel: tunnel, report: report)
                    } else {
                        let result = await tunnel.pin(target)
                        await self.record(event: "pin", cycle: cycle, interface: target, result: result, detail: phase, tunnel: tunnel)
                    }
                    try? await Task.sleep(for: .seconds(self.statusProbeDelaySeconds))
                    if let status = await tunnel.refreshStatus() {
                        await self.record(event: "status", cycle: cycle, interface: target, result: nil, detail: phase, tunnel: tunnel, status: status)
                    }
                    try? await Task.sleep(for: .seconds(max(0, self.dwellSeconds - self.statusProbeDelaySeconds)))
                }
            }
            await self.record(event: "end", cycle: self.cycles, interface: nil, result: nil, detail: "", tunnel: tunnel)
        }
    }

    func cancel() {
        task?.cancel()
    }

    /// Bascule manuelle consignée dans le même CSV (si un protocole est ouvert) : utile pour les essais
    /// à la main (débranchement de l'interface épinglée, essai mono-interface).
    func recordManualPin(_ interface: NetInterface?, result: TunnelController.Roundtrip?, report: SwitchReport? = nil, tunnel: TunnelController) async {
        guard outputURL != nil else { return }
        await record(event: "pin", cycle: 0, interface: interface, result: result, detail: "manual", tunnel: tunnel, report: report)
    }

    private func record(event: String, cycle: Int, interface: NetInterface?, result: TunnelController.Roundtrip?, detail: String, tunnel: TunnelController, status: TunnelStatus? = nil, report: SwitchReport? = nil) async {
        guard let url = outputURL else { return }
        let now = report?.pinStartedAt ?? Date()
        let s = status ?? result?.reply.status
        let ok: String = {
            if let report { return report.outcome == .committed ? "1" : "0" }
            return result.map { $0.reply.ok ? "1" : "0" } ?? ""
        }()
        func ms(_ value: Double?) -> String { value.map { String(format: "%.1f", $0) } ?? "" }
        let fields: [String] = [
            ISO8601DateFormatter.journal.string(from: now),
            String(Int64(now.timeIntervalSince1970 * 1000)),
            event,
            String(cycle),
            interface.map { String($0.index) } ?? "",
            interface?.name ?? "",
            ok,
            result?.reply.providerElapsedMs.map { String(format: "%.2f", $0) } ?? ms(report?.pinMs),
            result.map { String(format: "%.2f", $0.roundtripMs) } ?? "",
            s?.lastHandshakeAge.map { String(format: "%.1f", $0) } ?? "",
            s.map { String($0.rxBytes) } ?? "",
            s.map { String($0.txBytes) } ?? "",
            s?.endpoint ?? "",
            Self.csvEscape(result?.reply.error.map { "\(detail) error=\($0)" } ?? detail),
            report.map { ms($0.preflightMs) } ?? "",
            ms(report?.verifyMs),
            ms(report?.rollbackMs),
            report?.outcome.rawValue ?? "",
            Self.csvEscape(report?.reason ?? ""),
        ]
        let line = fields.joined(separator: ",") + "\n"
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(line.utf8))
        }
    }

    private static func csvEscape(_ value: String) -> String {
        guard value.contains(where: { $0 == "," || $0 == "\"" || $0.isNewline }) else { return value }
        return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}

extension ISO8601DateFormatter {
    static let fileStamp: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate, .withTime, .withTimeZone]
        formatter.timeZone = .current
        return formatter
    }()
}
