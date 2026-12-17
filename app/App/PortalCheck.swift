// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — mode Voyage, T5 : le portail captif du réseau est-il passé ?
// Appelé AVANT d'allumer le mode, donc quand la page d'Apple sort encore en direct par le réseau
// de l'hôtel : c'est bien ce réseau qu'on interroge.

import Foundation
import AdeonaCore

enum PortalCheck {
    /// Ce qui bloque, en clair : `shown` pour l'interface (traduit), `logged` pour le journal (en
    /// français, I4).
    struct Blocked: Sendable {
        var shown: String
        var logged: String
    }

    /// `nil` = portail passé ; sinon ce qui bloque.
    static func blocked() async -> Blocked? {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 6
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        do {
            let (data, response) = try await session.data(from: Voyage.portalURL)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let body = String(decoding: data, as: UTF8.self)
            return Voyage.portalOpen(status: status, body: body) ? nil
                : Blocked(shown: String(localized: "page du réseau à la place de celle d'Apple"),
                          logged: "page du réseau à la place de celle d'Apple")
        } catch {
            return Blocked(shown: String(localized: "pas de réponse d'Apple : \(error.localizedDescription)"),
                           logged: "pas de réponse d'Apple : \(error.localizedDescription)")
        }
    }
}
