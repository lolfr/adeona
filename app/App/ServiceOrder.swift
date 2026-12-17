// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — ordre des services réseau de macOS (CDC §7, régime direct ; cadrage
// du 01/12, lot 1 : SPIKE AU BANC).
//
// Le trafic direct suit l'interface principale de macOS, c'est-à-dire le premier service UTILISABLE
// de cet ordre. Le changer déplace les NOUVELLES connexions (les anciennes restent sur l'ancien lien
// tant qu'il est branché, mesuré le 30/11) : ce fichier ne sert
// pour l'instant qu'au banc d'essai, pour mesurer avant de construire la bascule gardée.
//
// Mécanisme (T1) : `SCPreferences` avec une autorisation demandée par l'app, droit
// `system.preferences.network`. L'app n'est pas dans un bac à sable, elle peut donc le demander
// elle-même. À vérifier au banc : quand macOS affiche son invite, et combien de fois.

import Foundation
import Security
import SystemConfiguration

struct NetworkService: Identifiable, Hashable {
    /// Identifiant du service dans les préférences réseau (UUID).
    var id: String
    var name: String
    /// Interface BSD (`en0`) ; `nil` pour un service sans interface matérielle (VPN).
    var bsdName: String?
    var enabled: Bool
}

enum ServiceOrderError: LocalizedError {
    case preferences(String)
    case authorization(OSStatus)

    var errorDescription: String? {
        switch self {
        case .preferences(let step): return "préférences réseau : \(step) (\(SCErrorString(SCError())))"
        case .authorization(let status):
            return status == errAuthorizationCanceled ? "autorisation refusée" : "autorisation impossible (code \(status))"
        }
    }
}

@MainActor
enum ServiceOrder {
    private static let rightName = "system.preferences.network"
    /// Hors de l'acteur principal : `write` s'en sert depuis une tâche de fond.
    private nonisolated static let clientName: String = AdeonaIDs.app

    /// Autorisation gardée pour la vie de l'app : macOS n'a pas à redemander à chaque geste.
    private static var authorization: AuthorizationRef?

    /// Services du jeu courant, dans l'ordre de macOS. Lecture seule, sans autorisation.
    static func current() -> [NetworkService] {
        guard let prefs = SCPreferencesCreate(nil, clientName as CFString, nil),
              let set = SCNetworkSetCopyCurrent(prefs),
              let order = SCNetworkSetGetServiceOrder(set) as? [String] else { return [] }
        return order.compactMap { id in
            guard let service = SCNetworkServiceCopy(prefs, id as CFString) else { return nil }
            let interface = SCNetworkServiceGetInterface(service)
            return NetworkService(
                id: id,
                name: (SCNetworkServiceGetName(service) as String?) ?? id,
                bsdName: interface.flatMap { SCNetworkInterfaceGetBSDName($0) as String? },
                enabled: SCNetworkServiceGetEnabled(service)
            )
        }
    }

    /// L'ordre donné, avec `serviceID` en tête ; les autres gardent leur ordre relatif.
    static func order(_ order: [String], withFirst serviceID: String) -> [String] {
        guard order.contains(serviceID) else { return order }
        return [serviceID] + order.filter { $0 != serviceID }
    }

    struct Applied {
        /// Temps passé à obtenir l'autorisation (invite de macOS comprise).
        var authorizationMs: Double
        /// Temps passé à écrire et appliquer les préférences.
        var applyMs: Double
    }

    /// Écrit l'ordre des services et l'applique, sur le fil appelant (banc d'essai, geste brut).
    static func apply(_ order: [String]) throws -> Applied {
        let authStart = DispatchTime.now()
        let auth = try authorize()
        let authMs = Double(DispatchTime.now().uptimeNanoseconds - authStart.uptimeNanoseconds) / 1_000_000
        return Applied(authorizationMs: authMs, applyMs: try write(order, auth))
    }

    /// Même chose, l'écriture HORS du fil principal : au spike du 30/11 elle a pris jusqu'à 6,2 s
    /// (retours au Wi-Fi), et la bascule gardée ne doit pas figer l'interface pendant ce temps.
    /// L'autorisation, elle, se demande sur le fil principal (invite Touch ID, une fois par session).
    static func applyInBackground(_ order: [String]) async throws -> Applied {
        let authStart = DispatchTime.now()
        let auth = Authorized(ref: try authorize())
        let authMs = Double(DispatchTime.now().uptimeNanoseconds - authStart.uptimeNanoseconds) / 1_000_000
        let applyMs = try await Task.detached { try ServiceOrder.write(order, auth.ref) }.value
        return Applied(authorizationMs: authMs, applyMs: applyMs)
    }

    /// Référence d'autorisation passée à la tâche d'écriture.
    private struct Authorized: @unchecked Sendable {
        let ref: AuthorizationRef
    }

    /// Écriture proprement dite ; rend sa durée en millisecondes.
    private nonisolated static func write(_ order: [String], _ auth: AuthorizationRef) throws -> Double {
        let start = DispatchTime.now()
        guard let prefs = SCPreferencesCreateWithAuthorization(nil, clientName as CFString, nil, auth) else {
            throw ServiceOrderError.preferences("ouverture")
        }
        guard SCPreferencesLock(prefs, true) else { throw ServiceOrderError.preferences("verrou") }
        defer { SCPreferencesUnlock(prefs) }
        guard let set = SCNetworkSetCopyCurrent(prefs) else { throw ServiceOrderError.preferences("jeu courant") }
        guard SCNetworkSetSetServiceOrder(set, order as CFArray) else { throw ServiceOrderError.preferences("ordre") }
        guard SCPreferencesCommitChanges(prefs) else { throw ServiceOrderError.preferences("écriture") }
        guard SCPreferencesApplyChanges(prefs) else { throw ServiceOrderError.preferences("application") }
        return Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
    }

    /// Obtient le droit `system.preferences.network`, avec invite si nécessaire.
    private static func authorize() throws -> AuthorizationRef {
        if authorization == nil {
            var created: AuthorizationRef?
            let status = AuthorizationCreate(nil, nil, [], &created)
            guard status == errAuthorizationSuccess, let created else { throw ServiceOrderError.authorization(status) }
            authorization = created
        }
        guard let auth = authorization else { throw ServiceOrderError.authorization(errAuthorizationInternal) }
        let status: OSStatus = rightName.withCString { name in
            var item = AuthorizationItem(name: name, valueLength: 0, value: nil, flags: 0)
            return withUnsafeMutablePointer(to: &item) { pointer in
                var rights = AuthorizationRights(count: 1, items: pointer)
                return AuthorizationCopyRights(auth, &rights, nil, [.interactionAllowed, .extendRights, .preAuthorize], nil)
            }
        }
        guard status == errAuthorizationSuccess else { throw ServiceOrderError.authorization(status) }
        return auth
    }
}
