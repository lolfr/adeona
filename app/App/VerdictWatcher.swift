// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — localisation de panne (F8), lot 2 : l'étage « Mac seul ». Cadrage
// du 08/12 (V1 à V7).
//
// À chaque tour de 30 s de la sonde du score, quatre mesures du Mac :
//   P  une cible publique, en ICMP par l'interface porteuse        (mesurée ici)
//   H  le hub par cette interface                                  (le tour du score)
//   T  le hub par le tunnel                                        (les échos de la surveillance)
//   M  le broker de la maison, en TCP                              (mesuré ici)
// Les règles et le moment d'annoncer vivent dans AdeonaCore (`Verdict`, `VerdictTracker`,
// testés). Ici : mesurer, et écrire au journal quand le verdict change.
//
// Le verdict INFORME. Il ne déclenche aucune bascule (CDC §9.2). Depuis le lot 3, les mesures de
// la sonde du VPS (`ProbeChannel`) départagent « maison » et « tunnel de la maison » ; canal fermé
// ou sonde muette, ce cas reste « indéterminé ».
//
// Coût : 3 échos et 2 connexions TCP par tour, quelques centaines d'octets.

import Foundation
import AdeonaCore

@Observable
@MainActor
final class VerdictWatcher {
    /// Dernier verdict annoncé (deux tours de suite au même endroit).
    private(set) var verdict = Verdict(.none, String(localized: "Tout répond."))
    /// Les quatre mesures du dernier tour.
    private(set) var sight: MacSight?

    /// Étage 2 : ce que disent les sondes, lu à chaque tour (lot 3). Sans canal : rien de lu.
    @ObservationIgnored var probes: () -> ProbeSight = { .unread }
    /// Appelé à chaque verdict annoncé (notifications « relais », cadrage du 12/12).
    @ObservationIgnored var onChange: ((Verdict) -> Void)?
    @ObservationIgnored private var tracker = VerdictTracker()
    @ObservationIgnored private var tunnelSent = 0
    @ObservationIgnored private var tunnelReceived = 0
    @ObservationIgnored private var busy = false
    @ObservationIgnored private let echo = DarwinEchoProbe()

    /// Un écho de la surveillance par le tunnel (`nil` = perdu).
    func noteTunnelEcho(_ rttMs: Double?) {
        tunnelSent += 1
        if rttMs != nil { tunnelReceived += 1 }
    }

    /// Un tour. `carrierRound` : le tour du score de l'interface qui porte le tunnel.
    func round(carrierIndex: UInt32?, carrierRound: ProbeRound?, tunnelRunning: Bool, journal: Journal) async {
        // Un tour à la fois : les mesures durent jusqu'à quelques secondes sur un réseau muet.
        guard !busy else { return }
        busy = true
        defer { busy = false }

        let hubTunnel: Reach = tunnelRunning ? Reach.from(sent: tunnelSent, received: tunnelReceived) : .unknown
        tunnelSent = 0
        tunnelReceived = 0
        let hubDirect: Reach = carrierRound.map { Reach.from(sent: $0.sent, received: $0.rttMs.count) } ?? .unknown

        var answered = 0
        for _ in 0..<3 where await echo.echo(to: VerdictTargets.publicHost, interfaceIndex: carrierIndex, timeout: .seconds(1)) != nil {
            answered += 1
        }
        let publicTarget = Reach.from(sent: 3, received: answered)

        // M : le broker de la maison (`[Home] Broker` du profil). Sans maison, non mesuré.
        var home = Reach.unknown
        if tunnelRunning, let broker = SiteProfileStore.shared.profile.home?.broker {
            var connected = 0
            for _ in 0..<2 {
                let ok = await Task.detached {
                    DarwinTcpProbe.connects(host: broker.host, port: broker.port, timeout: .seconds(2))
                }.value
                if ok { connected += 1 }
            }
            home = Reach.from(sent: 2, received: connected)
        }

        let current = MacSight(publicTarget: publicTarget, hubDirect: hubDirect, hubTunnel: hubTunnel, home: home)
        sight = current
        let seen = probes()
        guard let change = tracker.note(Verdict.locate(mac: current, probes: seen)) else { return }
        verdict = change
        onChange?(change)
        let sonde = seen.vpsAge.map { "sonde VPS il y a \(Int($0)) s : maison par le tunnel \(seen.vpsToHomeTunnel.rawValue), par ailleurs \(seen.vpsToHomeOther.rawValue)" } ?? "sondes non lues"
        let measures = "public \(publicTarget.rawValue) · hub \(hubDirect.rawValue) · tunnel \(hubTunnel.rawValue) · maison \(home.rawValue) · \(sonde)"
        if change.isTrouble {
            // Le journal reste en français (I4) : le verdict y est recalculé dans cette langue.
            let logged = Localization.withLanguage("fr") { "\(change.place.label.uppercased()) · \(Verdict.locate(mac: current, probes: seen).sentence)" }
            journal.log("verdict : \(logged) · \(measures)")
        } else {
            journal.log("verdict : tout répond de nouveau · \(measures)")
        }
    }
}
