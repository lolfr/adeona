// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — retour express : quitter le forfait dès qu'une connexion gratuite apparaît.
// Cadrage du 12/12 (T1-T7,
// T3 révisé : même preuve qu'un retour ordinaire, resserrée dans le temps).
//
// Le retour ordinaire (`ReturnPolicy`) attend 3 tours de mesure sans perte, un toutes les 30 s :
// 1 min 30 au moins sur le forfait. Quand le tunnel est AU FORFAIT (iPhone, routeur mobile) et
// qu'une interface GRATUITE mieux classée APPARAÎT, ces 3 tours sont faits tout de suite, espacés
// de 5 s : environ 12 s. La décision reste celle de `ReturnPolicy` (3 tours propres, anti-rebond,
// suspension après un clic), et la bascule reste gardée.
//
// Valeur pure : l'app dit quelles interfaces viennent d'apparaître et laquelle porte le tunnel.

import Foundation

/// Série de mesures du retour express : une perte relance UNE fois la série de
/// `ExpressReturn.rounds` mesures (portail tout juste passé, Wi-Fi qui s'installe), au lieu de
/// rendre aussitôt la main au rythme normal (30 s par tour, 1 min 30 au moins).
public struct ExpressSeries: Sendable, Equatable {
    /// Séries relancées après une perte, au plus.
    public static let restarts = 1

    public enum Step: Sendable, Equatable {
        /// Mesure propre : poser la question du retour.
        case ask
        /// Perte : nouvelle série de mesures.
        case restart
        /// Perte, plus de relance : rythme normal.
        case giveUp
    }

    /// Mesures propres de la série en cours.
    public private(set) var clean = 0
    public private(set) var restartsUsed = 0

    public init() {}

    public mutating func measured(clean isClean: Bool) -> Step {
        if isClean {
            clean += 1
            return .ask
        }
        clean = 0
        guard restartsUsed < Self.restarts else { return .giveUp }
        restartsUsed += 1
        return .restart
    }
}

public enum ExpressReturn {
    /// Tours de mesure de la rafale, et leur espacement (départ à départ).
    public static let rounds = 3
    public static let spacing: TimeInterval = 5

    /// L'interface à mesurer en rafale, ou `nil`. `appeared` : devenues utilisables à l'instant.
    /// Au forfait seulement (T1), vers une interface gratuite mieux classée (T2) ; la mieux classée
    /// si plusieurs apparaissent ensemble.
    public static func candidate(appeared: [InterfaceInfo], carrier: InterfaceInfo?, order: FallbackOrder,
                                 mode: MonitorMode) -> InterfaceInfo? {
        guard mode == .follow, let carrier, carrier.kind.isMetered else { return nil }
        let carrierRank = order.rank(carrier.kind)
        return order.sorted(appeared).first {
            $0.isUsable && !$0.kind.isMetered && $0.index != carrier.index && order.rank($0.kind) < carrierRank
        }
    }
}
