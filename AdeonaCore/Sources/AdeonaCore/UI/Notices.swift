// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — notifications macOS : ce qu'elles disent et quand elles se taisent.
// Cadrage du 12/12 (T1-T6).
//
// Trois sujets, une notification affichée au plus par sujet (même identifiant : la suivante
// REMPLACE la précédente) :
//   · connexion  repli automatique sur une connexion de secours (N1) → retour (N2)
//   · relais     le relais ne répond pas (verdict « hub », N3) → il répond de nouveau (N4)
//   · tunnel     aucune connexion ne fait passer le tunnel (dégradé, N3) → rétabli (N4)
//
// Anti-bruit (T5) : un épisode ne s'ouvre pas deux fois en 5 minutes. Un repli de plus dans ce
// délai est retenu ; s'il se referme avant la fin du délai, rien n'est dit (l'état est revenu à la
// normale) ; sinon il est montré à la fin du délai. Une seule mise à jour par épisode (l'estimation
// du retour, T3). Valeurs pures : l'app fournit l'heure et livre ce qui sort.

import Foundation

public struct Notice: Sendable, Equatable {
    public enum Subject: String, Sendable, CaseIterable {
        case connection = "connexion"
        case relay = "relais"
        case tunnel = "tunnel"
        /// Sortie Maison du mode Voyage : la maison ne répond plus → elle
        /// répond de nouveau.
        case homeExit = "sortie-maison"
    }

    /// Ouvre un épisode, le met à jour, ou le referme.
    public enum Role: Sendable, Equatable {
        case opening, update, closing
    }

    public var subject: Subject
    public var role: Role
    public var title: String
    public var body: String
    /// Bouton « Revenir maintenant » (T4) : seulement quand une connexion habituelle est là.
    public var offersReturn: Bool
    /// Urgente (« time sensitive ») : passe les modes Concentration qui l'autorisent (demande du
    /// 12/12). Seulement ce qui demande d'agir maintenant : un repli AU FORFAIT, le tunnel en panne,
    /// le relais injoignable. Un retour à la normale, un repli gratuit : non.
    public var urgent: Bool
    /// Ouverture retenue ce délai avant d'être montrée ; une fermeture arrivée entre-temps efface
    /// les deux (demande du 14/12 : pas d'alerte urgente pour 2 s sans tunnel en changeant de réseau).
    public var grace: TimeInterval
    /// Bouton « Sortir par la maison » (N2) : la maison répond de nouveau après un repli.
    public var offersHomeExit: Bool

    public init(subject: Subject, role: Role, title: String, body: String, offersReturn: Bool = false, urgent: Bool = false,
                grace: TimeInterval = 0, offersHomeExit: Bool = false) {
        self.subject = subject
        self.role = role
        self.title = title
        self.body = body
        self.offersReturn = offersReturn
        self.urgent = urgent
        self.grace = grace
        self.offersHomeExit = offersHomeExit
    }
}

/// Textes des notifications, dans le vocabulaire de `PlainText`.
public enum NoticeText {
    public static var returnNowLabel: String { tr("Revenir maintenant") }

    /// N1 : repli automatique réussi. `preferredName` : la connexion mieux classée si elle est déjà
    /// revenue ; `estimate` : délai restant avant d'y passer, s'il est calculable ;
    /// `preferredMetered` : elle est au forfait elle aussi, ce n'est donc pas un « retour ».
    public static func fallback(carrierName: String?, metered: Bool, preferredName: String?,
                                estimate: TimeInterval?, preferredMetered: Bool = false,
                                role: Notice.Role = .opening) -> Notice {
        let carrier = carrierName.map { tr("« \($0) »") } ?? tr("une connexion de secours")
        let cost = metered ? tr(", au forfait") : ""
        let back: String
        if let preferredName, preferredMetered {
            let when = estimate.map(delay) ?? tr("une à deux minutes après son retour")
            back = tr("Passage automatique sur « \(preferredName) », au forfait lui aussi mais mieux classé, \(when), ou tout de suite avec « \(returnNowLabel) ».")
        } else if let preferredName, let estimate {
            back = tr("Retour automatique sur « \(preferredName) » \(delay(estimate)), ou tout de suite avec « \(returnNowLabel) ».")
        } else if let preferredName {
            back = tr("Retour automatique sur « \(preferredName) » une à deux minutes après son retour, ou tout de suite avec « \(returnNowLabel) ».")
        } else {
            back = tr("Retour automatique une à deux minutes après celui de la connexion habituelle, ou à la main depuis le menu.")
        }
        return Notice(subject: .connection, role: role, title: tr("Connexion de secours"),
                      body: tr("Le tunnel passe par \(carrier)\(cost). \(back)"), offersReturn: preferredName != nil, urgent: metered)
    }

    /// N2 : retour automatique réussi. Vers une connexion au forfait (mieux classée dans l'ordre de
    /// secours), ce n'est pas la fin du secours : la notification ouverte est mise à jour, sans son.
    public static func returned(targetName: String?, metered: Bool = false) -> Notice {
        let name = targetName.map { tr("« \($0) »") } ?? tr("la connexion habituelle")
        if metered {
            return Notice(subject: .connection, role: .update, title: tr("Connexion de secours"),
                          body: tr("Le tunnel passe par \(name), au forfait, mieux classée dans l'ordre de secours. Retour automatique une à deux minutes après celui de la connexion habituelle."))
        }
        return Notice(subject: .connection, role: .closing, title: tr("Connexion habituelle"),
                      body: tr("Le tunnel est de retour sur \(name)."))
    }

    /// N3 : le relais ne répond pas (verdict « hub »).
    public static func relayDown() -> Notice {
        Notice(subject: .relay, role: .opening, title: tr("Relais injoignable"),
               body: tr("Le relais ne répond pas, alors qu'Internet fonctionne. L'accès à la maison par le relais est interrompu."),
               urgent: true)
    }

    /// N4 : le relais répond de nouveau.
    public static func relayBack() -> Notice {
        Notice(subject: .relay, role: .closing, title: tr("Relais rétabli"), body: tr("Le relais répond de nouveau."))
    }

    /// N3 : aucune connexion ne fait passer le tunnel (surveillance « dégradée »).
    public static func tunnelDown() -> Notice {
        Notice(subject: .tunnel, role: .opening, title: tr("Tunnel en panne"),
               body: tr("Aucune connexion de secours ne fait passer le tunnel. Adeona réessaie seule."), urgent: true,
               grace: tunnelDownGrace)
    }

    /// Le tunnel est en panne parce que la seule connexion de secours a un portail à passer :
    /// à la place de « Tunnel en panne », ce qu'il y a à faire. Même sujet : elle
    /// remplace l'alerte de panne retenue ou affichée.
    public static func portalBlocked(networkName: String?) -> Notice {
        let name = networkName.map { tr("« \($0) »") } ?? tr("Ce réseau")
        return Notice(subject: .tunnel, role: .opening, title: tr("Portail à passer"),
                      body: tr("\(name) demande de passer son portail : la fenêtre de macOS s'ouvre d'elle-même. Le tunnel y passera dès le portail franchi."),
                      grace: tunnelDownGrace)
    }

    /// Une panne qui ne dure pas ce délai n'est pas annoncée (demande du 14/12).
    public static let tunnelDownGrace: TimeInterval = 10

    /// N4 : le tunnel passe de nouveau.
    public static func tunnelBack(viaName: String?) -> Notice {
        let via = viaName.map { tr(" par « \($0) »") } ?? ""
        return Notice(subject: .tunnel, role: .closing, title: tr("Tunnel rétabli"), body: tr("Le tunnel fonctionne de nouveau\(via)."))
    }

    /// Libellé du bouton de la notification « la maison répond de nouveau » (N2).
    public static func homeExitLabel(homeName: String) -> String { tr("Sortir par \(homeName)") }

    /// N2 : en mode Voyage, sortie Maison, la maison ne répond plus ; le trafic sort par le relais.
    /// Pas urgente : Internet continue de passer.
    public static func homeExitDown(homeName: String) -> Notice {
        Notice(subject: .homeExit, role: .opening, title: tr("\(homeName) ne répond plus"),
               body: tr("Mode Voyage : Internet ne sortait plus par \(homeName). Le trafic sort maintenant par le relais. Une notification dira quand \(homeName) répond de nouveau."))
    }

    /// N2 : la maison répond de nouveau ; le retour est proposé, jamais fait d'office.
    public static func homeExitBack(homeName: String) -> Notice {
        Notice(subject: .homeExit, role: .closing, title: tr("\(homeName) répond de nouveau"),
               body: tr("Le trafic sort toujours par le relais. « \(homeExitLabel(homeName: homeName)) » pour y revenir : les connexions ouvertes seront coupées une fois."),
               offersHomeExit: true)
    }

    /// « dans quelques secondes », « dans moins d'une minute », « dans 1 min environ »,
    /// « dans 3 min environ ». Le cran « moins d'une minute » évite d'annoncer « 1 min » pour 40 s.
    public static func delay(_ seconds: TimeInterval) -> String {
        if seconds <= 20 { return tr("dans quelques secondes") }
        if seconds < 50 { return tr("dans moins d'une minute") }
        let minutes = max(1, Int((seconds / 60).rounded()))
        return tr("dans \(minutes) min environ")
    }
}

/// Le garde-fou contre le bruit (T5).
public struct NoticeGate: Sendable, Equatable {
    /// Deux ouvertures d'un même sujet sont espacées d'au moins ce délai.
    public var window: TimeInterval

    private var lastOpening: [Notice.Subject: Date] = [:]
    private var held: [Notice.Subject: Notice] = [:]
    /// Quand chaque ouverture retenue pourra être montrée (espacement, ou `grace` de la notice).
    private var heldUntil: [Notice.Subject: Date] = [:]
    private var open: Set<Notice.Subject> = []
    private var updated: Set<Notice.Subject> = []
    private var shownBody: [Notice.Subject: String] = [:]

    public init(window: TimeInterval = 300) {
        self.window = window
    }

    /// Ce qu'il faut afficher maintenant pour cette notification, ou `nil`.
    public mutating func submit(_ notice: Notice, now: Date) -> Notice? {
        let subject = notice.subject
        switch notice.role {
        case .opening:
            // Épisode déjà affiché (second repli iPhone → routeur, panne annoncée deux fois) : le
            // texte affiché est remplacé sans bruit s'il a changé, sinon rien.
            if open.contains(subject) {
                guard shownBody[subject] != notice.body else { return nil }
                shownBody[subject] = notice.body
                var replaced = notice
                replaced.role = .update
                return replaced
            }
            var release = now.addingTimeInterval(notice.grace)
            if let last = lastOpening[subject] { release = max(release, last.addingTimeInterval(window)) }
            if release > now {
                // Une ouverture déjà retenue garde son échéance : une panne annoncée deux fois ne
                // repousse pas l'alerte.
                if held[subject] == nil { heldUntil[subject] = release }
                held[subject] = notice
                return nil
            }
            return show(notice, now: now)
        case .update:
            if held[subject] != nil {
                var opening = notice
                opening.role = .opening
                held[subject] = opening
                return nil
            }
            guard open.contains(subject), !updated.contains(subject) else { return nil }
            updated.insert(subject)
            shownBody[subject] = notice.body
            return notice
        case .closing:
            if held.removeValue(forKey: subject) != nil {
                heldUntil[subject] = nil
                return nil
            }
            guard open.remove(subject) != nil else { return nil }
            updated.remove(subject)
            shownBody[subject] = nil
            return notice
        }
    }

    /// Les ouvertures retenues dont le délai est passé, à afficher maintenant.
    public mutating func due(now: Date) -> [Notice] {
        var out: [Notice] = []
        for subject in Notice.Subject.allCases {
            guard let notice = held[subject], let until = heldUntil[subject], now >= until else { continue }
            held[subject] = nil
            heldUntil[subject] = nil
            out.append(show(notice, now: now))
        }
        return out
    }

    /// L'épisode s'est fini sans fermeture à annoncer (retour à la main, tunnel arrêté) : il est
    /// refermé en silence, et un repli retenu est oublié.
    public mutating func dismiss(_ subject: Notice.Subject) {
        open.remove(subject)
        held[subject] = nil
        heldUntil[subject] = nil
        updated.remove(subject)
        shownBody[subject] = nil
    }

    /// Un épisode est-il affiché (ouvert, pas encore refermé) pour ce sujet ?
    public func isOpen(_ subject: Notice.Subject) -> Bool { open.contains(subject) }

    private mutating func show(_ notice: Notice, now: Date) -> Notice {
        lastOpening[notice.subject] = now
        open.insert(notice.subject)
        updated.remove(notice.subject)
        shownBody[notice.subject] = notice.body
        return notice
    }
}
