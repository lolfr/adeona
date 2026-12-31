// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — portail captif d'une interface de repli.
//
// Mode Voyage allumé sur l'iPhone, un Wi-Fi à portail apparaît : chaque pré-vol vers lui est
// refusé (les échos vers le hub n'en sortent pas tant que le portail n'est pas passé). Le
// tunnel, dégradé, en refaisait un à chaque tour : 12 en une minute, et une notification
// « Tunnel en panne » alors qu'il suffisait de passer le portail (la fenêtre de macOS s'ouvre
// d'elle-même : ses requêtes sont liées à l'interface, hors du tunnel).
//
// Règle : un pré-vol refusé vers une interface, ou un Wi-Fi qui apparaît, fait tester son portail
// PAR CETTE INTERFACE (fait par l'appelant). Pendant le test et tant qu'un portail est constaté,
// l'interface est écartée du repli (plus de pré-vols) ; le portail est retesté toutes les
// `recheck` secondes ; dès qu'il est passé, l'appelant retente la bascule tout de suite.
// Une interface sans réponse d'Apple n'est PAS écartée : rien ne dit qu'elle a un portail.
//
// Valeur pure : l'appelant fait les requêtes et fournit l'heure.

import Foundation

/// Ce que dit le test de portail fait par une interface.
public enum PortalVerdict: Sendable, Equatable {
    /// La page d'Apple est revenue : pas de portail (ou portail passé).
    case open
    /// Une autre page est revenue à la place : portail à passer.
    case portal
    /// Pas de réponse : on ne sait rien.
    case noAnswer
}

public struct CaptivePortalWatch: Sendable, Equatable {
    /// Délai entre deux tests d'un portail constaté.
    public static let recheck: TimeInterval = 3

    public enum State: Sendable, Equatable {
        /// Test en cours ; `wasBlocked` : un portail avait déjà été constaté.
        case checking(wasBlocked: Bool)
        case blocked(nextCheck: Date)
    }

    public enum Outcome: Sendable, Equatable {
        case none
        /// Portail constaté pour la première fois : le dire.
        case blocked
        /// Le portail est passé : retenter la bascule tout de suite.
        case passed
        /// Pas de portail au premier test : l'interface reprend sa place sans attendre.
        case clear
    }

    public private(set) var states: [UInt32: State] = [:]

    public init() {}

    /// Interfaces écartées du repli : portail en test ou constaté.
    public var excluded: Set<UInt32> { Set(states.keys) }

    public func isBlocked(_ interface: UInt32) -> Bool {
        switch states[interface] {
        case .blocked?, .checking(wasBlocked: true)?: return true
        default: return false
        }
    }

    /// Pré-vol refusé vers cette interface, ou Wi-Fi apparu : rend vrai s'il faut tester son
    /// portail maintenant (pas déjà en test ni constaté).
    public mutating func suspect(_ interface: UInt32) -> Bool {
        guard states[interface] == nil else { return false }
        states[interface] = .checking(wasBlocked: false)
        return true
    }

    /// Résultat d'un test.
    public mutating func result(_ interface: UInt32, _ verdict: PortalVerdict, now: Date) -> Outcome {
        guard case .checking(let wasBlocked)? = states[interface] else { return .none }
        switch verdict {
        case .portal:
            states[interface] = .blocked(nextCheck: now.addingTimeInterval(Self.recheck))
            return wasBlocked ? .none : .blocked
        case .open:
            states[interface] = nil
            return wasBlocked ? .passed : .clear
        case .noAnswer:
            // Un portail déjà constaté reste écarté (la page peut tarder) ; sinon, rien n'est su.
            if wasBlocked {
                states[interface] = .blocked(nextCheck: now.addingTimeInterval(Self.recheck))
                return .none
            }
            states[interface] = nil
            return .clear
        }
    }

    /// Portails constatés à retester maintenant (ils passent « en test »).
    public mutating func due(now: Date) -> [UInt32] {
        let ready = states.compactMap { interface, state -> UInt32? in
            if case .blocked(let next) = state, now >= next { return interface }
            return nil
        }.sorted()
        for interface in ready { states[interface] = .checking(wasBlocked: true) }
        return ready
    }

    /// L'interface a disparu : on l'oublie.
    public mutating func forget(_ interface: UInt32) { states[interface] = nil }
}
