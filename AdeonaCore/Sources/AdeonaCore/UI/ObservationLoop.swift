// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — suivi continu d'une valeur observée.

import Observation

/// Suit une valeur calculée à partir de sources `@Observable` : `read` est relu à chaque changement
/// d'une de ses sources, et `apply` reçoit le résultat.
///
/// `withObservationTracking` ne prévient qu'une fois : il faut se réabonner après chaque changement.
/// Chaque `start` ouvre donc UN suivi qui dure autant que `owner`. À appeler une seule fois par
/// valeur suivie, jamais depuis `apply` ni depuis un autre suivi : les abonnements s'ajouteraient
/// sans jamais se fermer, et chaque changement coûterait plus cher que le précédent.
@MainActor
public enum ObservationLoop {
    public static func start<Owner: AnyObject & Sendable, Value>(
        _ owner: Owner,
        read: @escaping @MainActor (Owner) -> Value,
        apply: @escaping @MainActor (Owner, Value) -> Void
    ) {
        let value = withObservationTracking { read(owner) } onChange: { [weak owner] in
            Task { @MainActor [weak owner] in
                guard let owner else { return }
                start(owner, read: read, apply: apply)
            }
        }
        apply(owner, value)
    }
}
