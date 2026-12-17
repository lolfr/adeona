// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — sonde du score des interfaces (CDC F1, cadrage du 01/12, lot 1).
// Toutes les 30 s, 3 échos ICMP par interface utilisable vers l'endpoint du hub, PAR cette interface.
// Le calcul (fenêtre de 10 min, médiane, perte, score) vit dans AdeonaCore (`Scoreboard`, testé) ;
// ce fichier ne fait que sonder et publier. Le SCORE n'entraîne aucune décision (T5). Depuis le
// 02/12, la PERTE des derniers tours sert au retour automatique du mode Suivi (`cleanRounds`).
//
// Coût : environ 1,5 Mo par jour et par interface. Pas de téléchargement, donc pas de mode éco.

import Foundation
import AdeonaCore

@Observable
@MainActor
final class InterfaceScorer {
    /// Change à chaque tour : les vues qui lisent `snapshot` se rafraîchissent.
    private(set) var generation = 0
    /// Heure du dernier tour abouti.
    private(set) var lastRoundAt: Date?

    @ObservationIgnored private var board = Scoreboard()
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private let echo = DarwinEchoProbe()
    /// Interfaces utilisables au dernier relevé (`noteInterfaces`).
    @ObservationIgnored private var usableSeen: Set<UInt32> = []
    /// Appelé à la fin de chaque tour, mesures enregistrées : les interfaces vues à ce tour et le
    /// tour de celles qui ont été sondées. Pour les statistiques (cadrage du 06/12).
    @ObservationIgnored var onRound: (([InterfaceInfo], [UInt32: ProbeRound]) -> Void)?

    /// Démarre la boucle. `interfaces` et `host` sont relus à chaque tour : la liste des interfaces
    /// et la configuration du tunnel changent en cours de route.
    func start(interfaces: @escaping @MainActor () -> [InterfaceInfo], host: @escaping @MainActor () -> String?) {
        guard task == nil else { return }
        let interval = board.config.interval
        task = Task { [weak self] in
            while !Task.isCancelled {
                await self?.round(interfaces: interfaces(), host: host())
                try? await Task.sleep(for: .seconds(interval))
            }
        }
    }

    /// Mesures par interface. `carrier` et `tunnelRttMs` : l'interface qui porte le tunnel et son RTT
    /// par le tunnel, s'il répond — garde-fou « ICMP filtré » (T6).
    func snapshot(carrier: UInt32?, tunnelRttMs: Double?) -> [UInt32: InterfaceMetrics] {
        _ = generation
        var result: [UInt32: InterfaceMetrics] = [:]
        for index in board.interfaces {
            result[index] = board.metrics(for: index, tunnelRttMs: index == carrier ? tunnelRttMs : nil)
        }
        return result
    }

    /// À chaque changement de la liste des interfaces : oublie les mesures de celles qui ne sont plus
    /// utilisables (elles referont leurs preuves), et rend celles qui viennent de le devenir.
    func noteInterfaces(_ infos: [InterfaceInfo]) -> [InterfaceInfo] {
        let usable = Set(infos.filter(\.isUsable).map(\.index))
        let gone = usableSeen.subtracting(usable)
        for index in gone { board.forget(index) }
        let appeared = infos.filter { $0.isUsable && !usableSeen.contains($0.index) }
        usableSeen = usable
        if !gone.isEmpty { generation += 1 }
        return appeared
    }

    /// Retour express (cadrage du 12/12) : `count` tours de mesure d'UNE interface, espacés de
    /// `spacing` secondes de départ à départ, enregistrés comme les autres. `afterEach` reçoit
    /// « tour sans perte » et dit s'il faut continuer.
    func expressRounds(for index: UInt32, host: String, count: Int, spacing: TimeInterval,
                       afterEach: (Bool) async -> Bool) async {
        let echoes = board.config.echoesPerRound
        for attempt in 0..<count {
            let started = ContinuousClock.now
            var rtts: [Double] = []
            for shot in 0..<echoes {
                if let rtt = await echo.echo(to: host, interfaceIndex: index, timeout: .seconds(1)) { rtts.append(rtt) }
                if shot < echoes - 1 { try? await Task.sleep(for: .milliseconds(200)) }
            }
            // L'interface a pu disparaître pendant la rafale : rien n'est gardé pour elle.
            guard usableSeen.contains(index) else { return }
            board.record(ProbeRound(at: Date(), sent: echoes, rttMs: rtts), for: index)
            generation += 1
            guard await afterEach(rtts.count == echoes), attempt < count - 1 else { return }
            let next = started.advanced(by: .seconds(spacing))
            if next > ContinuousClock.now { try? await Task.sleep(until: next, clock: .continuous) }
        }
    }

    /// Délai avant le prochain tour de mesure (estimation du retour, notifications) ; `nil` avant
    /// le premier tour.
    func nextRoundIn(now: Date = Date()) -> TimeInterval? {
        guard let lastRoundAt else { return nil }
        return max(0, lastRoundAt.addingTimeInterval(board.config.interval).timeIntervalSince(now))
    }

    /// Derniers tours consécutifs sans perte d'une interface (retour automatique, `ReturnPolicy`).
    func cleanRounds(for index: UInt32) -> Int {
        board.trailingCleanRounds(for: index)
    }

    private func round(interfaces: [InterfaceInfo], host: String?) async {
        let usable = interfaces.filter(\.isUsable)
        // Sans configuration du tunnel, pas d'endpoint : rien à mesurer, et on ne garde rien de périmé.
        guard let host, !usable.isEmpty else {
            board.prune(now: Date(), keeping: [])
            generation += 1
            // Rien de sondé, mais les interfaces ont été vues : leur disponibilité s'enregistre.
            onRound?(interfaces, [:])
            return
        }
        let count = board.config.echoesPerRound
        let echo = self.echo
        // Les interfaces en parallèle, les échos d'une interface à la suite (200 ms d'écart).
        let rounds = await withTaskGroup(of: (UInt32, ProbeRound).self) { group in
            for interface in usable {
                let index = interface.index
                group.addTask {
                    var rtts: [Double] = []
                    for attempt in 0..<count {
                        if let rtt = await echo.echo(to: host, interfaceIndex: index, timeout: .seconds(1)) { rtts.append(rtt) }
                        if attempt < count - 1 { try? await Task.sleep(for: .milliseconds(200)) }
                    }
                    return (index, ProbeRound(at: Date(), sent: count, rttMs: rtts))
                }
            }
            var collected: [(UInt32, ProbeRound)] = []
            for await result in group { collected.append(result) }
            return collected
        }
        for (index, round) in rounds { board.record(round, for: index) }
        board.prune(now: Date(), keeping: Set(usable.map(\.index)))
        lastRoundAt = Date()
        generation += 1
        onRound?(interfaces, Dictionary(rounds, uniquingKeysWith: { first, _ in first }))
    }
}
