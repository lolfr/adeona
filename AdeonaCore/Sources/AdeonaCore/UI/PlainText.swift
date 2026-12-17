// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — vocabulaire grand public de la fenêtre et du menu (refonte d'interface du 12/12).
// Les textes de `MenuText`, `VerdictText` et `VoyageText` restent ceux du moteur et du journal ;
// ceux-ci les reformulent pour quelqu'un qui ne connaît ni le hub ni le RTT.
// Lexique : hub → relais · score → qualité · RTT → temps de réponse · porteuse → connexion
// utilisée · Suivi / Manuel / Verrouillé → Automatique / Manuel / Fixe.
// Le ton ne porte jamais seul une information : chaque texte se suffit (§7).

import Foundation

// MARK: - Qualité d'une connexion

/// Qualité d'une interface en quatre crans, dérivée du score (seuils alignés sur
/// `InterfaceScore.glyph` : 90 et plus « excellente », 0 « sans réponse »).
public enum Quality: Sendable, Equatable, CaseIterable {
    /// Interface inactive ou sans adresse.
    case unavailable
    /// Utilisable, trop peu de mesures pour un score.
    case measuring
    case excellent, good, fair, poor
    /// Score nul : plus aucun écho ne revient.
    case silent

    public static func of(score: Int?, usable: Bool) -> Quality {
        guard usable else { return .unavailable }
        guard let score else { return .measuring }
        switch score {
        case 90...: return .excellent
        case 70..<90: return .good
        case 50..<70: return .fair
        case 1..<50: return .poor
        default: return .silent
        }
    }

    public static func of(_ row: UIState.Row) -> Quality {
        of(score: row.score, usable: row.info.isUsable)
    }

    public var label: String {
        switch self {
        case .unavailable: return tr("Inactive")
        case .measuring: return tr("Mesure en cours")
        case .excellent: return tr("Excellente")
        case .good: return tr("Bonne")
        case .fair: return tr("Moyenne")
        case .poor: return tr("Faible")
        case .silent: return tr("Sans réponse")
        }
    }

    /// Barres allumées sur quatre (la jauge dit la même chose que le mot).
    public var bars: Int {
        switch self {
        case .excellent: return 4
        case .good: return 3
        case .fair: return 2
        case .poor: return 1
        case .unavailable, .measuring, .silent: return 0
        }
    }

    public var tone: Headline.Tone {
        switch self {
        case .excellent, .good: return .good
        case .fair, .poor: return .warning
        case .silent: return .bad
        case .unavailable, .measuring: return .neutral
        }
    }
}

// MARK: - Textes

public enum PlainText {

    // MARK: État général

    /// Titre de l'Aperçu et de l'en-tête du menu.
    public static func title(_ headline: Headline) -> String {
        switch headline {
        case .allGood: return tr("Tout fonctionne")
        case .switching: return tr("Changement de connexion…")
        case .recovering: return tr("Reconnexion du tunnel…")
        case .degraded: return tr("Le tunnel ne répond plus")
        case .connecting: return tr("Connexion du tunnel…")
        case .off: return tr("Tunnel coupé")
        }
    }

    /// Phrase sous le titre : où passe le trafic, et ce qu'Adeona fera en cas de panne.
    public static func summary(_ state: UIState, mode: MonitorMode, mutedSeconds: Int? = nil) -> String {
        let carrier = state.carrier.map { tr("« \($0.displayName) »") }
        switch state.headline {
        case .allGood:
            let text: String
            switch (state.carrier?.displayName, state.rttMs.map { Int($0.rounded()) }) {
            case let (name?, ms?): text = tr("Le Mac passe par « \(name) » et le tunnel répond en \(ms) ms.")
            case let (name?, nil): text = tr("Le Mac passe par « \(name) ».")
            case let (nil, ms?): text = tr("Le tunnel n'est attaché à aucune connexion précise et le tunnel répond en \(ms) ms.")
            case (nil, nil): text = tr("Le tunnel n'est attaché à aucune connexion précise.")
            }
            return text + " " + modeConsequence(mode)
        case .switching:
            let target = state.rows.first(where: \.isSwitchTarget).map { "« \($0.info.displayName) »" } ?? tr("une autre connexion")
            return tr("Passage sur \(target) ; vos sessions restent ouvertes pendant le changement.")
        case .recovering:
            return tr("Le tunnel ne répondait plus : Adeona le relance sans changer de connexion.")
        case .degraded:
            let since = mutedSeconds.map { tr(" depuis \($0) s") } ?? ""
            let base = tr("Le relais ne répond plus par \(carrier ?? tr("la connexion actuelle"))\(since).")
            return mode == .follow
                ? base + " " + tr("Adeona cherche une autre connexion.")
                : base + " " + tr("Choisissez une autre connexion, ou passez en mode Automatique.")
        case .connecting:
            return tr("Connexion au relais en cours.")
        case .off:
            let direct = state.direct.map { tr(" par « \($0.displayName) »") } ?? ""
            return tr("Le trafic passe en direct\(direct). Rien ne passe par le relais.")
        }
    }

    /// Étape d'un changement de connexion en cours, sans le vocabulaire du banc (pré-vol, épinglage).
    public static func switchStep(_ phase: SwitchPhase, previousName: String?) -> LineText {
        switch phase {
        case .preflight: return LineText(tr("Vérification de la nouvelle connexion…"), .warning)
        case .pin: return LineText(tr("Changement de connexion…"), .warning)
        case .verify: return LineText(tr("Vérification que le trafic passe…"), .warning)
        case .rollback: return LineText(tr("Échec : retour sur \(previousName ?? tr("la connexion précédente"))…"), .bad)
        }
    }

    // MARK: Changement de connexion (mode de bascule)

    /// Ordre d'affichage : le cas courant d'abord.
    public static let modes: [MonitorMode] = [.follow, .manual, .locked]

    public static func modeLabel(_ mode: MonitorMode) -> String {
        switch mode {
        case .follow: return tr("Automatique")
        case .manual: return tr("Manuel")
        case .locked: return tr("Fixe")
        }
    }

    public static func modeHelp(_ mode: MonitorMode, order: FallbackOrder = .standard) -> String {
        switch mode {
        case .follow:
            return tr("En cas de panne, Adeona passe seule à la connexion de secours suivante : \(order.kinds.map(\.label).joined(separator: ", ")). Quand la connexion habituelle revient, il y retourne seul au bout d'une à deux minutes, ou tout de suite si vous la choisissez.")
        case .manual:
            return tr("Vous choisissez la connexion. En cas de panne, Adeona relance le tunnel sans en changer.")
        case .locked:
            return tr("La connexion choisie est imposée : aucun changement automatique.")
        }
    }

    /// Le tunnel vient de se replier seul sur une connexion de secours (mode Automatique) : dire
    /// que le retour se fera seul, mais pas tout de suite, et qu'on peut le faire soi-même.
    /// Le retour attend trois mesures sans perte de la connexion habituelle, 30 s chacune
    /// (`ReturnPolicy`) : 1 min 30 mesurée le 02/12, d'où « une à deux minutes ».
    public static func backupNotice(carrierName: String?, metered: Bool) -> LineText {
        let cost = metered ? tr(", au forfait") : ""
        let head = carrierName.map { tr("◎ Connexion de secours : « \($0) »\(cost)") } ?? tr("◎ Connexion de secours en service\(cost)")
        return LineText(tr("\(head) · retour automatique une à deux minutes après celui de la connexion habituelle, ou tout de suite en la choisissant"), .warning)
    }

    static func modeConsequence(_ mode: MonitorMode) -> String {
        switch mode {
        case .follow: return tr("En cas de panne, Adeona change seule de connexion sans couper vos sessions.")
        case .manual: return tr("En cas de panne, Adeona relance le tunnel ; le choix de la connexion vous revient.")
        case .locked: return tr("La connexion est fixée : Adeona ne la changera pas.")
        }
    }

    // MARK: Accès à la maison (routes par le hub)

    public static var routingQuestion: String { tr("Pour joindre la maison, passer par le relais") }

    /// Mot court de la tuile « Accès à la maison ».
    public static func routeTitle(tunnel: TunnelPhase, routing: HubRouting, splitOn: Bool?) -> String {
        guard tunnel == .up else { return tr("Sans relais") }
        switch routing {
        case .always: return tr("Par le relais")
        case .never: return tr("Direct")
        case .automatic:
            switch splitOn {
            case .some(false): return tr("Direct")
            case .some(true): return tr("Par le relais")
            case .none: return tr("Inconnu")
            }
        }
    }

    /// Phrase qui explique le mot.
    public static func routeSentence(tunnel: TunnelPhase, routing: HubRouting, splitOn: Bool?) -> String {
        guard tunnel == .up else { return tr("Le tunnel est coupé : la maison n'est joignable que si vous y êtes.") }
        switch routing {
        case .always: return tr("Toujours par le relais, même sur le réseau de la maison.")
        case .never: return tr("Toujours en direct, même hors de la maison.")
        case .automatic:
            switch splitOn {
            case .some(false): return tr("Vous êtes sur le réseau de la maison : accès direct.")
            case .some(true): return tr("Hors de la maison : passage par le relais.")
            case .none: return tr("L'extension n'a pas encore dit par où passent les routes.")
            }
        }
    }

    public static func routingHelp(_ routing: HubRouting) -> String {
        switch routing {
        case .automatic: return tr("À la maison, les appareils sont joints directement ; ailleurs, par le relais.")
        case .always: return tr("Tout ce qui va vers la maison passe par le relais, où que vous soyez.")
        case .never: return tr("Rien ne passe par le relais pour joindre la maison.")
        }
    }

    // MARK: Mesures commentées

    /// Ce qu'un temps de réponse permet, en clair.
    public static func responseComment(_ ms: Double?) -> String {
        guard let ms else { return tr("Aucune réponse") }
        switch ms {
        case ..<30: return tr("Idéal pour la visio et le jeu")
        case ..<80: return tr("Convient à la visio")
        case ..<150: return tr("Correct pour un usage courant")
        default: return tr("Lent : les appels risquent de saccader")
        }
    }

    /// « 0 % de pertes », « 2,5 % de pertes ».
    public static func lossText(_ pct: Double?) -> String {
        guard let pct else { return tr("Pertes non mesurées") }
        let value = pct == pct.rounded() ? "\(Int(pct))" : decimal(pct, digits: 1)
        return tr("\(value) % de pertes")
    }

    /// Ligne courte des listes : « Réactivité 12 ms · aucune perte ».
    public static func shortMeasures(_ metrics: InterfaceMetrics?) -> String {
        guard let metrics else { return tr("Pas encore mesurée") }
        let rtt = metrics.rttMs.map { tr("Réactivité \(Int($0.rounded())) ms") } ?? tr("Aucune réponse")
        guard let loss = metrics.lossPct else { return rtt }
        return loss == 0 ? tr("\(rtt) · aucune perte") : rtt + " · " + lossText(loss)
    }

    /// Seconde ligne d'une connexion dans les listes.
    public static func role(_ row: UIState.Row, in state: UIState, order: FallbackOrder) -> String {
        if row.isSwitchTarget { return tr("Changement en cours…") }
        if row.isCarrier { return tr("Utilisée") }
        guard row.info.isUsable else { return tr("Non branchée") }
        if state.tunnel != .up, row.isDirect { return tr("Utilisée en direct") }
        let candidates = order.sorted(state.rows.map(\.info)).filter { $0.isUsable && $0.index != state.carrier?.index }
        if let position = candidates.firstIndex(where: { $0.index == row.info.index }) {
            return tr("Secours n° \(position + 1)")
        }
        return tr("Disponible")
    }

    // MARK: Où se situe la panne (F8)

    public struct Hop: Sendable, Equatable, Identifiable {
        public enum Status: Sendable, Equatable { case ok, failing, unknown }
        public var name: String
        public var status: Status
        public var id: String { name }

        public var caption: String {
            switch status {
            case .ok: return tr("répond")
            case .failing: return tr("ne répond pas")
            case .unknown: return tr("non mesuré")
            }
        }
    }

    /// La chaîne Ce réseau → Internet → Relais → Tunnel → Maison, tirée des mesures du Mac.
    /// `homeName` : le nom affiché de la maison (réglage, « Maison » par défaut).
    public static func hops(_ sight: MacSight, verdict: Verdict, homeName: String = PlainText.defaultHomeName) -> [Hop] {
        func status(_ reach: Reach) -> Hop.Status {
            switch reach {
            case .ok: return .ok
            case .ko: return .failing
            case .unknown: return .unknown
            }
        }
        let anyAnswer = [sight.publicTarget, sight.hubDirect, sight.hubTunnel].contains(.ok)
        let network: Hop.Status = verdict.place == .mac && !anyAnswer ? .failing : (anyAnswer ? .ok : .unknown)
        let relay: Hop.Status = (sight.hubDirect == .ok || sight.hubTunnel == .ok) ? .ok
            : (sight.hubDirect == .ko ? .failing : .unknown)
        return [
            Hop(name: tr("Ce réseau"), status: network),
            Hop(name: tr("Internet"), status: status(sight.publicTarget)),
            Hop(name: tr("Relais"), status: relay),
            Hop(name: tr("Tunnel"), status: status(sight.hubTunnel)),
            Hop(name: homeName, status: status(sight.home)),
        ]
    }

    /// Conclusion du verdict en clair ; `nil` quand tout répond.
    public static func diagnosis(_ verdict: Verdict) -> String? {
        switch verdict.place {
        case .none: return nil
        case .mac:
            return tr("Le problème vient du réseau auquel le Mac est connecté (câble, borne, portail d'accès ou DNS), pas du relais ni de la maison.")
        case .hub: return tr("Le relais ne répond pas, alors qu'Internet fonctionne.")
        case .tunnel: return tr("Le relais répond, mais pas par le tunnel : ce réseau filtre peut-être le tunnel.")
        case .homeTunnel: return tr("La maison est en ligne, mais son lien vers le relais est tombé.")
        case .home: return tr("La maison est injoignable de partout (connexion Internet, box ou serveur).")
        case .target: return tr("La maison répond ; seul un service précis ne répond pas.")
        case .undetermined: return tr("Panne non localisée : il manque une mesure pour conclure.")
        }
    }

    // MARK: Journal

    public static func eventKind(_ kind: AppEvent.Kind) -> String {
        switch kind {
        case .switching: return tr("Changement")
        case .outage: return tr("Problème")
        case .route: return tr("Accès maison")
        case .tunnel: return tr("Tunnel")
        }
    }

    // MARK: Mode Voyage

    public static var voyageTitle: String { tr("Mode Voyage") }
    public static var voyageHelp: String { tr("Tout le trafic Internet sort par le relais, utile sur un Wi-Fi public. Le réseau local reste en direct.") }

    // MARK: Nom et nombres

    /// Nom de la maison quand l'utilisateur n'en a pas donné (I8) : « Maison », « Home ».
    public static var defaultHomeName: String { tr("Maison") }

    /// Nombre décimal au format de la langue des textes (I7) : « 2,5 » en français, « 2.5 » en anglais.
    public static func decimal(_ value: Double, digits: Int) -> String {
        value.formatted(.number.precision(.fractionLength(digits)).locale(Localization.locale))
    }
}
