// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — localisation de panne (F8), lot 2 : quand ANNONCER un verdict.
// Un tour de mesure isolé ne suffit pas : une bascule en cours ou un écho perdu donnerait une fausse
// alerte. Une panne s'annonce quand deux tours de suite la placent au même endroit ; le retour à la
// normale s'annonce tout de suite.

import Foundation

/// Cibles que le Mac mesure pour le verdict (cadrage V5) : les mêmes que la sonde du VPS, pour
/// comparer à l'identique.
public enum VerdictTargets {
    /// P — cible publique, en ICMP par l'interface qui porte le tunnel.
    public static let publicHost = "1.1.1.1"
    // M — le broker de la maison, en TCP par le tunnel (ou en direct sur le LAN de la maison) :
    // `[Home] Broker` du profil de site. Sans lui, M n'est pas mesuré.
}

public struct VerdictTracker: Sendable {
    /// Tours consécutifs au même endroit avant d'annoncer une panne.
    public static let confirmations = 2

    /// Dernier verdict annoncé.
    public private(set) var announced = Verdict(.none, tr("Tout répond."))
    private var pending: Verdict.Place?
    private var streak = 0

    public init() {}

    /// Note le verdict d'un tour. Rend le verdict à annoncer s'il vient de changer, sinon `nil`.
    public mutating func note(_ verdict: Verdict) -> Verdict? {
        if verdict.place == announced.place {
            // Même endroit : la phrase peut évoluer (« muette depuis 4 min »), sans nouvelle annonce.
            announced = verdict
            pending = nil
            streak = 0
            return nil
        }
        if !verdict.isTrouble {
            announced = verdict
            pending = nil
            streak = 0
            return verdict
        }
        streak = pending == verdict.place ? streak + 1 : 1
        pending = verdict.place
        guard streak >= Self.confirmations else { return nil }
        announced = verdict
        pending = nil
        streak = 0
        return verdict
    }
}
