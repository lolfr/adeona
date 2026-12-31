// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — mode Voyage, volet T : « tout par le tunnel », allumé à la main.
// Cadrage du 10/12 (T1 à T8, essai E1).
//
// Exception assumée à D3 (CDC §3, §12.3) : le Mac sort sur Internet par le hub, seulement quand
// l'utilisateur l'allume. Ce fichier ne contient que des décisions pures : les routes à annoncer, le test
// du portail, et les textes. L'extension applique, l'app décide quand.

import Foundation

public enum Voyage {
    /// Ajoutés aux AllowedIPs du pair du hub pendant le mode (routage cryptographique de
    /// wireguard-go). L'IPv6 part au hub, qui ne la relaie pas (IPv4 seule en forward) : rien ne
    /// sort, mesuré en E1.
    public static let allowedIPs = ["0.0.0.0/0", "::/0"]

    /// Ce qui reste HORS du tunnel (T8) : réseau local et tailnet, plus les plages qui n'ont rien à
    /// faire sur Internet. Les routes annoncées sont le COMPLÉMENT de cette liste : on n'utilise pas
    /// les « routes exclues » de macOS, dont la priorité face à une route incluse plus précise (le
    /// hub `10.8.0.1/32` dans `10.0.0.0/8`) n'est pas garantie.
    public static let localIPv4 = [
        "0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16",
        "172.16.0.0/12", "192.168.0.0/16", "224.0.0.0/4", "240.0.0.0/4",
    ]
    /// `fc00::/7` couvre les adresses locales, dont celles du tailnet (`fd7a:115c:a1e0::/48`).
    public static let localIPv6 = ["fc00::/7", "fe80::/10", "ff00::/8"]

    /// L'Internet IPv6 (adresses globales). Les routes IPv6 du mode s'y limitent : le 11/12, avec le
    /// complément de `localIPv6`, le préfixe NAT64 `64:ff9b::/96` partait aussi dans le tunnel. Sur
    /// un iPhone sur un réseau mobile IPv6 seul, macOS traduit l'IPv4 vers ce préfixe (CLAT) : les paquets du
    /// tunnel lui-même vers le hub y repassaient, boucle, plus rien ne passait.
    /// `[À VÉRIFIER]` Un opérateur dont le préfixe NAT64 est DANS `2000::/3` ferait la même boucle.
    public static let internetIPv6 = "2000::/3"

    // Résolveur du mode, joint PAR LE TUNNEL (T4) : `[Hub] DNS` du profil de site, une adresse du
    // hub dans le tunnel (toujours annoncée, donc joignable même hors mode Voyage). Sans lui, le
    // mode ne s'allume pas : il n'y aurait pas de résolveur.

    /// Adresse IPv6 posée sur le tunnel pendant le mode, quand la configuration n'en a pas. Sans
    /// adresse IPv6, macOS ignore les routes IPv6 du tunnel et l'IPv6 sort EN DIRECT (essai du 11/12,
    /// iPhone sur réseau mobile : Cloudflare voyait l'adresse IPv6 de l'iPhone). Adresse locale (ULA) qui ne
    /// mène nulle part : l'IPv6 entre dans le tunnel, et le hub, qui ne la relaie pas, la jette.
    public static let ipv6Placeholder = "fd4e:4856:6f79:6167::a"

    /// Routes IPv4 annoncées par le tunnel pendant le mode.
    public static var routesIPv4: [String] { complement(of: localIPv4, bits: 32) }
    /// Routes IPv6 annoncées par le tunnel pendant le mode, sans le préfixe NAT64 (hub inconnu).
    public static var routesIPv6: [String] { [internetIPv6] }

    /// Préfixe NAT64 bien connu (RFC 6052), celui des réseaux mobiles IPv6 seuls avec CLAT.
    public static let nat64Prefix = "64:ff9b::/96"

    /// Routes IPv6 du mode, préfixe NAT64 compris, sauf l'adresse NAT64 de chaque hub.
    ///
    /// Essai (iPhone sur un réseau mobile en IPv6 seul) : macOS traduit lui-même une adresse IPv4
    /// LITTÉRALE vers ce préfixe (`curl https://1.1.1.1` partait vers `64:ff9b::101:101`) ; hors des
    /// routes du mode, ce trafic sortait en direct, adresse de l'opérateur visible : une fuite. Mais
    /// tout le préfixe dans le tunnel, c'était la boucle (version 14) : les paquets du
    /// tunnel vers le hub y repassaient. D'où le préfixe entier SAUF l'adresse NAT64 du hub.
    /// Le hub ne relaie pas l'IPv6 : ce trafic est jeté (fermé plutôt que fuyant). Sans adresse IPv4
    /// connue du hub (point d'accès donné par un nom), on garde l'ancienne règle, sans le préfixe.
    public static func routesIPv6(hubIPv4: [String]) -> [String] {
        let hubs = hubIPv4.filter { !$0.contains(":") }.map { "64:ff9b::\($0)/128" }
        guard !hubs.isEmpty, let scope = Prefix(nat64Prefix) else { return routesIPv6 }
        return [internetIPv6] + complement(of: hubs, bits: 128, within: scope)
    }

    // MARK: - Portail (T5)

    /// Page de test d'Apple, en HTTPS : derrière un portail, la poignée TLS échoue ou la page change.
    public static let portalURL = URL(string: "https://captive.apple.com/hotspot-detect.html")!

    /// Le portail est passé : la page d'Apple est arrivée telle quelle.
    public static func portalOpen(status: Int, body: String) -> Bool {
        status == 200 && body.range(of: "<BODY>Success</BODY>", options: .caseInsensitive) != nil
    }

    // MARK: - Complément de préfixes

    /// Tout l'espace d'adresses (`bits` = 32 ou 128) moins `excluded`, en préfixes les plus larges
    /// possibles. Préfixes illisibles ignorés.
    public static func complement(of excluded: [String], bits: Int) -> [String] {
        complement(of: excluded, bits: bits, within: Prefix(bytes: [UInt8](repeating: 0, count: bits / 8), length: 0))
    }

    /// `scope` moins `excluded`, en préfixes les plus larges possibles.
    static func complement(of excluded: [String], bits: Int, within scope: Prefix) -> [String] {
        let parsed = excluded.compactMap { Prefix($0) }.filter { $0.bytes.count * 8 == bits }
        var result: [Prefix] = []
        func walk(_ prefix: Prefix) {
            if parsed.contains(where: { $0.contains(prefix) }) { return }
            if !parsed.contains(where: { $0.overlaps(prefix) }) {
                result.append(prefix)
                return
            }
            let (left, right) = prefix.children()
            walk(left)
            walk(right)
        }
        walk(scope)
        return result.map(\.description)
    }

    struct Prefix: CustomStringConvertible {
        var bytes: [UInt8]
        var length: Int

        init(bytes: [UInt8], length: Int) {
            self.bytes = bytes
            self.length = length
        }

        init?(_ text: String) {
            let parts = text.split(separator: "/")
            guard parts.count == 2, let length = Int(parts[1]) else { return nil }
            let host = String(parts[0])
            var raw: [UInt8]
            if host.contains(":") {
                var address = in6_addr()
                guard inet_pton(AF_INET6, host, &address) == 1 else { return nil }
                raw = withUnsafeBytes(of: &address) { Array($0) }
            } else {
                var address = in_addr()
                guard inet_pton(AF_INET, host, &address) == 1 else { return nil }
                raw = withUnsafeBytes(of: &address) { Array($0) }
            }
            guard length >= 0, length <= raw.count * 8 else { return nil }
            self.init(bytes: raw, length: length)
            self.bytes = masked(to: length)
        }

        func bit(_ index: Int) -> Bool { bytes[index / 8] & (0x80 >> UInt8(index % 8)) != 0 }

        func masked(to length: Int) -> [UInt8] {
            bytes.enumerated().map { index, byte in
                let kept = max(0, min(8, length - index * 8))
                return kept == 0 ? 0 : byte & UInt8(truncatingIfNeeded: 0xFF << (8 - kept))
            }
        }

        /// Les deux préfixes de rang plus fin.
        func children() -> (Prefix, Prefix) {
            var right = bytes
            right[length / 8] |= 0x80 >> UInt8(length % 8)
            return (Prefix(bytes: bytes, length: length + 1), Prefix(bytes: right, length: length + 1))
        }

        /// `other` est entièrement dans `self`.
        func contains(_ other: Prefix) -> Bool {
            other.length >= length && other.masked(to: length) == bytes
        }

        func overlaps(_ other: Prefix) -> Bool { contains(other) || other.contains(self) }

        var description: String {
            if bytes.count == 4 {
                return bytes.map(String.init).joined(separator: ".") + "/\(length)"
            }
            let groups = stride(from: 0, to: 16, by: 2).map { String(UInt16(bytes[$0]) << 8 | UInt16(bytes[$0 + 1]), radix: 16) }
            return groups.joined(separator: ":") + "/\(length)"
        }
    }
}

/// Par où le mode Voyage sort sur Internet.
/// - `relay` : par le hub lui-même. Le choix courant : le plus souple, la latence la plus basse, et il
///   ne dépend pas de la maison.
/// - `home` : le hub renvoie le trafic à la maison, qui le fait sortir par sa box (adresse
///   résidentielle du pays de la maison : le streaming). Choix délibéré, le temps d'une séance : il
///   n'est pas gardé quand le mode s'éteint ou se suspend à la maison.
/// Allumage du mode Voyage au montage du tunnel : le
/// mode demandé ne s'allume qu'après la PREMIÈRE décision « maison ou pas » de la reconnaissance de
/// la maison. Sans cette attente, lancé à la maison, il s'allumait environ 4 s (tout Internet par le
/// hub, DNS du hub posé puis retiré) avant que la maison soit prouvée.
/// Hors de la maison, la décision tombe vite (réseau de la maison absent : au premier événement de
/// chemin ; preuve TLS échouée : au plus 2 s) ; à la maison, il faut la preuve puis 5 s stables, soit
/// 6 à 7 s mesurées. `maxWait` borne l'attente si rien ne tombe.
/// Une fois la première décision tombée, le portillon reste ouvert pour toute la montée : les
/// changements suivants (arrivée, départ) passent par la suspension ordinaire.
public struct VoyageStartGate: Sendable, Equatable {
    /// Décision maison mesurée à 6,5 s au lancement ; marge pour une preuve lente.
    public static let maxWait: TimeInterval = 12

    public enum Verdict: Sendable, Equatable { case home, away, timedOut }
    public enum Answer: Sendable, Equatable {
        /// Allumer maintenant (décision connue, ou délai maximum déjà passé).
        case now
        /// Attendre la décision ; l'allumage viendra de `decided` ou de `tick`.
        case wait
    }
    public enum Action: Sendable, Equatable {
        case none
        /// Ailleurs (ou délai maximum dépassé) : allumer le mode demandé.
        case turnOn(waitedMs: Double, timedOut: Bool)
        /// Maison prouvée : le mode demandé reste suspendu dès le montage.
        case suspended(waitedMs: Double)
    }

    public private(set) var verdict: Verdict?
    /// Demande d'allumage en attente, depuis.
    public private(set) var waitingSince: Date?
    /// Durée de la dernière attente, pour le journal.
    public private(set) var waitedMs: Double?

    public init() {}

    public var isWaiting: Bool { waitingSince != nil }

    /// Demande d'allumage.
    public mutating func request(now: Date) -> Answer {
        guard verdict == nil else { return .now }
        if waitingSince == nil { waitingSince = now }
        return .wait
    }

    /// Première décision de la reconnaissance de la maison (les suivantes sont ignorées).
    public mutating func decided(home: Bool, now: Date) -> Action {
        guard verdict == nil else { return .none }
        verdict = home ? .home : .away
        guard let since = waitingSince else { return .none }
        waitingSince = nil
        let ms = now.timeIntervalSince(since) * 1000
        waitedMs = ms
        return home ? .suspended(waitedMs: ms) : .turnOn(waitedMs: ms, timedOut: false)
    }

    /// Délai maximum : allumer quand même.
    public mutating func tick(now: Date) -> Action {
        guard verdict == nil, let since = waitingSince, now.timeIntervalSince(since) >= Self.maxWait else { return .none }
        verdict = .timedOut
        waitingSince = nil
        let ms = now.timeIntervalSince(since) * 1000
        waitedMs = ms
        return .turnOn(waitedMs: ms, timedOut: true)
    }

    /// Le mode n'est plus demandé : l'attente s'arrête, rien ne s'allumera.
    public mutating func cancel() { waitingSince = nil }
}

/// Réglages réseau du mode Voyage face à la maison (défaut : retour sur le Wi-Fi de la
/// maison, mode suspendu, sortie redevenue directe, mais DNS système resté sur le résolveur du hub).
public enum VoyageSettings {
    /// Les réglages sont construits « Voyage » seulement si le mode est appliqué ET que la maison
    /// n'est pas reconnue. Dès la maison prouvée, plus aucune construction n'y remet les routes ni
    /// les résolveurs du mode, même pendant la seconde où l'extinction est en cours (`adapter.update`)
    /// et où `on` est encore vrai : c'est dans cette fenêtre qu'une demande arrivée en même temps
    /// (retrait du split, changement de sortie) reposait les résolveurs du mode.
    public static func voyageBuild(on: Bool, homeRecognized: Bool) -> Bool { on && !homeRecognized }

    /// Des réglages SANS DNS ne retirent pas des résolveurs posés auparavant (constaté avec
    /// WireGuardKit) : passer de « avec » à « sans » exige d'effacer d'abord
    /// les réglages (`setTunnelNetworkSettings(nil)`).
    public static func clearsFirst(hadDNS: Bool, willHaveDNS: Bool) -> Bool { hadDNS && !willHaveDNS }
}

public enum VoyageExit: String, Codable, Sendable, CaseIterable {
    case relay
    case home
}

/// Surveillance de la sortie Maison. Valeurs pures : l'app fait les essais
/// toutes les `interval` secondes et applique ce qui en sort.
/// - Sortie Maison en service : Internet est essayé par le tunnel. Après
///   `failuresBeforeFallback` échecs de suite ALORS QUE le tunnel répond, la maison est déclarée
///   muette : retour d'office au relais (`fallBack`). Un échec tunnel en panne n'est pas compté :
///   ce n'est pas la maison qui manque.
/// - Après ce repli, la maison est essayée à son tour ; après `successesBeforeOffer` réponses de
///   suite, le retour est PROPOSÉ (`offerReturn`), jamais fait d'office : changer de sortie coupe
///   les connexions ouvertes, c'est à l'utilisateur de choisir le moment.
public struct HomeExitWatch: Sendable, Equatable {
    public static let interval: TimeInterval = 30
    public static let failuresBeforeFallback = 3
    public static let successesBeforeOffer = 3

    public enum State: Sendable, Equatable {
        /// Rien à surveiller (sortie Relais choisie, mode éteint).
        case idle
        /// Sortie Maison en service.
        case watching(failures: Int)
        /// Repli fait : on attend que la maison réponde de nouveau.
        case fellBack(successes: Int)
        /// Retour proposé ; plus rien à faire jusqu'au prochain choix.
        case offered
    }

    public enum Action: Sendable, Equatable {
        case none
        case fallBack
        case offerReturn
    }

    public private(set) var state: State = .idle

    public init() {}

    /// La sortie Maison vient d'être appliquée (choix de l'utilisateur ou retour proposé accepté).
    public mutating func homeExitApplied() { state = .watching(failures: 0) }

    /// Sortie Relais choisie à la main, ou mode éteint : on oublie tout.
    public mutating func reset() { state = .idle }

    /// Un repli est en cours (la maison n'a pas encore répondu de nouveau).
    public var hasFallenBack: Bool {
        if case .fellBack = state { return true }
        return false
    }

    /// Un essai d'Internet par la sortie Maison.
    public mutating func internetCheck(ok: Bool, tunnelAnswers: Bool) -> Action {
        guard case .watching(let failures) = state else { return .none }
        if ok { state = .watching(failures: 0); return .none }
        guard tunnelAnswers else { return .none }
        if failures + 1 >= Self.failuresBeforeFallback {
            state = .fellBack(successes: 0)
            return .fallBack
        }
        state = .watching(failures: failures + 1)
        return .none
    }

    /// Un essai de la maison, après un repli.
    public mutating func homeCheck(ok: Bool) -> Action {
        guard case .fellBack(let successes) = state else { return .none }
        guard ok else { state = .fellBack(successes: 0); return .none }
        if successes + 1 >= Self.successesBeforeOffer {
            state = .offered
            return .offerReturn
        }
        state = .fellBack(successes: successes + 1)
        return .none
    }
}

/// Où en est le mode, vu de l'app.
public enum VoyagePhase: Equatable, Sendable {
    case off
    /// Demandé, mais le tunnel est arrêté.
    case waitingTunnel
    case checkingPortal
    /// Demandé, en attente de la première décision « maison ou pas » au montage du tunnel.
    case waitingHome
    /// Demandé, refusé tant que le portail du réseau n'est pas passé (T5).
    case waitingPortal(String)
    case active
    /// Demandé, suspendu : le Mac est sur le réseau de la maison (T2).
    case suspendedAtHome
    case failed(String)
}

public enum VoyageText {
    public static let title = tr("Tout par le tunnel")

    public static func line(_ phase: VoyagePhase) -> LineText {
        switch phase {
        case .off:
            return LineText(tr("Éteint : seul le trafic vers la maison passe par le hub."))
        case .waitingTunnel:
            return LineText(tr("◎ Demandé : s'allumera quand le tunnel sera monté."), .warning)
        case .checkingPortal:
            return LineText(tr("◎ Vérification du portail de ce réseau…"), .warning)
        case .waitingHome:
            return LineText(tr("◎ Vérification du réseau : maison ou ailleurs…"), .warning)
        case .waitingPortal(let detail):
            return LineText(tr("◎ Passe d'abord le portail de ce réseau (\(detail)). Nouvel essai toutes les 15 s."), .warning)
        case .active:
            return LineText(tr("◉ Tout le trafic IPv4 sort par le hub, l'IPv6 est bloquée. Réseau local et tailnet restent en direct. Si le tunnel tombe, rien ne sort."), .good)
        case .suspendedAtHome:
            return LineText(tr("Suspendu : le Mac est sur le réseau de la maison. Il se rallumera ailleurs, après le portail."))
        case .failed(let detail):
            return LineText(tr("✕ Échec : \(detail)"), .bad)
        }
    }

    /// Libellés du sélecteur de sortie (N1).
    public static func exitLabel(_ exit: VoyageExit) -> String {
        switch exit {
        case .relay: return tr("Relais")
        case .home: return tr("Maison")
        }
    }

    /// Ligne sous le sélecteur : par où le trafic sort, et le repli éventuel. `homeName` : le nom
    /// affiché de la maison (réglage), `applied` : la sortie en service dans l'extension, si connue.
    public static func exitLine(wanted: VoyageExit, applied: VoyageExit?, fellBack: Bool, homeName: String) -> LineText {
        if fellBack, wanted == .relay {
            return LineText(tr("⚠ \(homeName) ne répond plus : sortie par le relais. Changer de sortie coupe une fois les connexions ouvertes."), .warning)
        }
        if let applied, applied != wanted {
            return LineText(tr("◎ Changement de sortie en cours…"), .warning)
        }
        switch wanted {
        case .relay:
            return LineText(tr("Sortie par le relais. Changer de sortie coupe une fois les connexions ouvertes."))
        case .home:
            return LineText(tr("Sortie par \(homeName) : son adresse, pour le streaming. Changer de sortie coupe une fois les connexions ouvertes."))
        }
    }
}
