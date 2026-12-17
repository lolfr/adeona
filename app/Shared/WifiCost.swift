// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — le réseau Wi-Fi courant est-il « coûteux » pour macOS ? (défaut D3 du 08/12)
//
// macOS marque ainsi le partage de connexion d'un iPhone rejoint en Wi-Fi (mesuré le 08/12 :
// `NWPath.isExpensive` vrai sur le Wi-Fi seul, tunnel monté, adresse 192.0.0.2). L'app et
// l'extension s'en servent pour classer ce Wi-Fi « iPhone », donc au forfait
// (`InterfaceKind.classify`). Lecture seule : rien ici ne décide.

import Foundation
import Network
import os

final class WifiCost: @unchecked Sendable {
    /// Unique, et vivant dès le premier accès : la réponse de macOS arrive un instant après. Qui
    /// en dépend à un moment critique (le relais de l'extension, à la panne) l'éveille à l'avance.
    static let shared = WifiCost()

    private let expensive = OSAllocatedUnfairLock(initialState: false)
    /// Heure de la première réponse « Wi-Fi connecté » de l'épisode en cours ; `nil` tant que macOS
    /// n'a pas répondu, et dès que le Wi-Fi n'est plus connecté.
    private let connectedSince = OSAllocatedUnfairLock<Date?>(initialState: nil)
    private let monitor = NWPathMonitor(requiredInterfaceType: .wifi)

    private init() {
        monitor.pathUpdateHandler = { [expensive, connectedSince] path in
            let value = path.status == .satisfied && path.isExpensive
            expensive.withLock { $0 = value }
            let connected = path.status == .satisfied
            connectedSince.withLock { since in
                if !connected { since = nil } else if since == nil { since = Date() }
            }
        }
        monitor.start(queue: .global(qos: .utility))
    }

    /// Faux tant que macOS n'a pas répondu, et quand le Wi-Fi n'est pas connecté.
    var isExpensive: Bool { expensive.withLock { $0 } }

    /// macOS a-t-il dit, pour le Wi-Fi connecté en ce moment, s'il est coûteux ? Tant que non,
    /// `isExpensive` vaut faux PAR DÉFAUT : le partage de l'iPhone passerait pour un Wi-Fi gratuit.
    var isKnown: Bool { connectedSince.withLock { $0 } != nil }

    /// Attend la réponse de macOS sur le Wi-Fi connecté (retour express, cadrage du 12/12 §4).
    /// Faux si elle n'est pas venue dans le délai.
    func waitUntilKnown(timeout: Duration) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !isKnown {
            guard clock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return true
    }
}
