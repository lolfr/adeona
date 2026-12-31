// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — reconnaissance du réseau de la maison (CDC §7.4) : décision pure, sans réseau ni horloge.
//
// L'appelant (l'extension) fournit les observations : interfaces candidates à chaque événement de
// chemin, résultat des preuves TLS, et un tic par seconde. Le détecteur répond par des actions :
// lancer une preuve, annoncer ou retirer les préfixes du split. Tout est daté par l'appelant, ce qui
// rend la logique testable sans attendre.
//
// Règles (cadrage du 30/11, T2, T3, T5) :
// - candidate = interface physique portant une adresse IPv4 du réseau de la maison ;
// - preuve = connexion TLS vers le broker par CETTE interface, certificat valide pour le nom
//   attendu (faite par l'appelant) ;
// - asymétrie : retirer le split exige une preuve réussie PUIS `stableSeconds` sans changement ;
//   le moindre doute (plus de candidate, candidate différente, preuve échouée) le rétablit aussitôt ;
//   une seule tolérance, décidée le 02/12 : un dépassement de délai isolé est retenté une fois
//   (voir `proofResult`) ;
// - contrôle périodique toutes les `recheckSeconds`, et à chaque événement de chemin.
//
// Écart assumé au cadrage (T2) : l'adresse MAC de la passerelle n'est pas encore lue. La preuve TLS
// porte seule la sécurité ; la passerelle n'aurait ajouté qu'un filtre préalable.

import Foundation

/// Interface physique portant une adresse du LAN visé.
public struct HomeCandidate: Sendable, Equatable {
    public var ifName: String
    public var ifIndex: UInt32
    public var ipv4: String

    public init(ifName: String, ifIndex: UInt32, ipv4: String) {
        self.ifName = ifName
        self.ifIndex = ifIndex
        self.ipv4 = ipv4
    }
}

public enum HomeAction: Sendable, Equatable {
    /// Lancer une preuve TLS par cette interface (l'appelant n'en lance pas deux à la fois).
    case prove(HomeCandidate)
    /// Annoncer (`true`) ou retirer (`false`) les préfixes du split, avec la raison à journaliser.
    case setSplit(Bool, reason: String)
}

public struct HomeDetector: Sendable {
    public var subnet: String
    public var stableSeconds: TimeInterval
    public var recheckSeconds: TimeInterval

    /// Décision courante : split annoncé (passage par le hub) ? Vrai au départ, comme le tunnel.
    public private(set) var splitOn = true
    public private(set) var reason = "démarrage : passage par le hub"
    public private(set) var candidate: HomeCandidate?
    /// Une première décision « maison ou pas » est tombée : maison prouvée (split
    /// retiré), ou réseau de la maison absent, ou preuve échouée. Tant qu'elle ne l'est pas, le mode
    /// Voyage ne s'allume pas (`VoyageStartGate`). La maison n'est jamais décidée sans les
    /// `stableSeconds` de stabilité ; l'absence l'est dès le premier événement de chemin.
    public private(set) var decided = false

    private var provenAt: Date?
    private var lastProofAt: Date?
    private var proofPending = false
    /// Un dépassement de délai vient d'être retenté ; le suivant rétablira le hub.
    private var retriedInconclusive = false

    /// `subnet` : `[Home] Subnet` du profil de site.
    public init(subnet: String, stableSeconds: TimeInterval = 5, recheckSeconds: TimeInterval = 60) {
        self.subnet = subnet
        self.stableSeconds = stableSeconds
        self.recheckSeconds = recheckSeconds
    }

    /// Événement de chemin : interfaces physiques et leurs adresses IPv4 (`utun` exclues par l'appelant).
    public mutating func observe(_ interfaces: [HomeCandidate], now: Date) -> [HomeAction] {
        let found = interfaces.first { Self.ipv4($0.ipv4, isIn: subnet) }
        var actions: [HomeAction] = []
        guard let found else {
            if candidate != nil { reset() }
            candidate = nil
            decided = true
            if let action = announce("réseau de la maison absent") { actions.append(action) }
            return actions
        }
        if found != candidate {
            reset()
            candidate = found
            if let action = announce("interface candidate changée (\(found.ifName))") { actions.append(action) }
        }
        // Contrôle à chaque événement de chemin, même candidate inchangée.
        if !proofPending {
            proofPending = true
            actions.append(.prove(found))
        }
        return actions
    }

    /// Résultat d'une preuve. Ignoré s'il concerne une candidate qui n'est plus la bonne.
    ///
    /// `inconclusive` : la preuve n'a pas ÉCHOUÉ, elle n'a pas ABOUTI à temps (délai dépassé). Mesuré
    /// le 02/12 : un Mac occupé à compiler dépasse les 2 s alors que la poignée TLS en prend 0,01 au
    /// repos, et chaque dépassement renvoyait les routes par le hub pour une dizaine de secondes (9
    /// fois dans la journée). Choix du 02/12 : le PREMIER dépassement, split retiré,
    /// relance une preuve au lieu de rétablir le hub ; le second de suite le rétablit. Un échec
    /// franc (certificat refusé, connexion refusée, interface absente) reste sanctionné aussitôt.
    /// Coût assumé : jusqu'à 2 s de plus en direct en cas de doute réel.
    public mutating func proofResult(_ ok: Bool, for proven: HomeCandidate, detail: String, inconclusive: Bool = false, now: Date) -> [HomeAction] {
        guard proven == candidate else { return [] }
        proofPending = false
        lastProofAt = now
        if ok {
            if provenAt == nil { provenAt = now }
            retriedInconclusive = false
            return []
        }
        if inconclusive, !splitOn, !retriedInconclusive {
            retriedInconclusive = true
            proofPending = true
            return [.prove(proven)]
        }
        retriedInconclusive = false
        provenAt = nil
        decided = true
        return announce("preuve TLS échouée par \(proven.ifName) : \(detail)").map { [$0] } ?? []
    }

    /// Tic (une fois par seconde) : retrait après stabilité, contrôle périodique.
    public mutating func tick(now: Date) -> [HomeAction] {
        guard let candidate else { return [] }
        var actions: [HomeAction] = []
        if splitOn, let provenAt, now.timeIntervalSince(provenAt) >= stableSeconds {
            splitOn = false
            decided = true
            reason = "maison reconnue par \(candidate.ifName) · certificat OK"
            actions.append(.setSplit(false, reason: reason))
        }
        // Contrôle périodique ; ou première preuve, si l'état a été remis à zéro (applyFailed) sans
        // nouvel événement de chemin pour la relancer.
        let due = lastProofAt.map { now.timeIntervalSince($0) >= recheckSeconds } ?? true
        if !proofPending, due {
            proofPending = true
            actions.append(.prove(candidate))
        }
        return actions
    }

    /// L'appelant n'a pas pu appliquer la décision : on revient à l'état sûr et on repartira de zéro.
    public mutating func applyFailed(now: Date) {
        reset()
        splitOn = true
        decided = true
        reason = "application des routes échouée : passage par le hub"
    }

    // MARK: - Privé

    private mutating func reset() {
        provenAt = nil
        lastProofAt = nil
        proofPending = false
        retriedInconclusive = false
    }

    /// Rétablit le passage par le hub s'il n'y est pas déjà (rien à faire sinon).
    private mutating func announce(_ why: String) -> HomeAction? {
        provenAt = nil
        guard !splitOn else { return nil }
        splitOn = true
        reason = why
        return .setSplit(true, reason: why)
    }

    static func ipv4(_ address: String, isIn cidr: String) -> Bool {
        let parts = cidr.split(separator: "/")
        guard parts.count == 2, let length = UInt32(parts[1]), length <= 32,
              let net = parse(String(parts[0])), let addr = parse(address) else { return false }
        let mask: UInt32 = length == 0 ? 0 : ~UInt32(0) << (32 - length)
        return addr & mask == net & mask
    }

    private static func parse(_ dotted: String) -> UInt32? {
        let octets = dotted.split(separator: ".")
        guard octets.count == 4 else { return nil }
        var value: UInt32 = 0
        for octet in octets {
            guard let byte = UInt8(octet) else { return nil }
            value = value << 8 | UInt32(byte)
        }
        return value
    }
}
