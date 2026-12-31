// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — notifications macOS (cadrage du 12/12,
// T1-T6). Ce qu'elles disent et quand elles se taisent vit dans AdeonaCore
// (`NoticeText`, `NoticeGate`, testés) ; ici : l'autorisation, l'envoi, le bouton.
//
// Un identifiant par sujet : la notification suivante d'un même sujet REMPLACE la précédente dans
// le centre de notifications au lieu de s'y empiler. App fermée, rien n'est envoyé : l'extension
// n'a pas d'interface ; ses faits sont relus au retour de l'app, comme avant.

import Foundation
import AdeonaCore
import UserNotifications

@MainActor
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    /// « Revenir maintenant » touché dans une notification (T4).
    var onReturnNow: (() -> Void)?
    /// « Sortir par la maison » touché (mode Voyage), et son libellé, qui suit
    /// le nom de la maison des Réglages.
    var onHomeExit: (() -> Void)?
    var homeExitLabel: () -> String = { NoticeText.homeExitLabel(homeName: String(localized: "Maison")) }

    private var gate = NoticeGate()
    private var journal: Journal?
    nonisolated private static let category = "connexion-de-secours"
    nonisolated private static let returnAction = "revenir"
    nonisolated private static let homeExitCategory = "sortie-maison"
    nonisolated private static let homeExitAction = "sortir-par-la-maison"

    func start(journal: Journal, enabled: Bool) {
        self.journal = journal
        UNUserNotificationCenter.current().delegate = self
        registerCategories()
        if enabled { requestAuthorization() }
    }

    /// Les boutons des notifications. Reposés avant chaque notification « la maison répond de
    /// nouveau » : son libellé porte le nom de la maison, modifiable dans les Réglages.
    private func registerCategories() {
        let back = UNNotificationAction(identifier: Self.returnAction, title: NoticeText.returnNowLabel, options: [])
        let home = UNNotificationAction(identifier: Self.homeExitAction, title: homeExitLabel(), options: [])
        UNUserNotificationCenter.current().setNotificationCategories([
            UNNotificationCategory(identifier: Self.category, actions: [back], intentIdentifiers: []),
            UNNotificationCategory(identifier: Self.homeExitCategory, actions: [home], intentIdentifiers: []),
        ])
    }

    /// Demandée au lancement et quand la case des Réglages est cochée ; macOS ne la pose qu'une fois.
    func requestAuthorization() {
        Task { [weak self] in
            do {
                let granted = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
                self?.journal?.log("notifications : \(granted ? "autorisées" : "refusées dans Réglages Système")")
                await self?.logSettings()
            } catch {
                self?.journal?.log("notifications : autorisation impossible (\(error.localizedDescription))")
            }
        }
    }

    /// Une notification proposée. La garde passe toujours, même case décochée : l'état des épisodes
    /// reste juste si l'on recoche en pleine panne.
    func submit(_ notice: Notice, enabled: Bool) {
        guard let shown = gate.submit(notice, now: Date()) else { return }
        if enabled { deliver(shown) }
    }

    /// Toutes les 2 s : les replis retenus par l'anti-bruit dont le délai est passé.
    func tick(enabled: Bool) {
        for notice in gate.due(now: Date()) where enabled { deliver(notice) }
    }

    func isOpen(_ subject: Notice.Subject) -> Bool { gate.isOpen(subject) }

    /// Ce que macOS dit des réglages de l'app : autorisée ne veut pas dire affichée (diagnostic du
    /// 12/12 : deux notifications envoyées sans erreur, aucune bannière).
    func logSettings() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        func on(_ value: UNNotificationSetting) -> String {
            switch value {
            case .enabled: return "oui"
            case .disabled: return "NON"
            case .notSupported: return "non pris en charge"
            @unknown default: return "?"
            }
        }
        let style: String
        switch settings.alertStyle {
        case .none: style = "AUCUN"
        case .banner: style = "bannières"
        case .alert: style = "alertes"
        @unknown default: style = "?"
        }
        let status: String
        switch settings.authorizationStatus {
        case .authorized: status = "autorisée"
        case .denied: status = "REFUSÉE"
        case .notDetermined: status = "pas encore demandée"
        case .provisional: status = "provisoire"
        case .ephemeral: status = "éphémère"
        @unknown default: status = "?"
        }
        journal?.log("notifications : réglages macOS · \(status) · style \(style) · alertes \(on(settings.alertSetting)) · centre \(on(settings.notificationCenterSetting)) · son \(on(settings.soundSetting)) · urgentes \(on(settings.timeSensitiveSetting))")
    }

    /// Fin d'épisode sans rien à dire : la notification affichée est retirée du centre.
    func dismiss(_ subject: Notice.Subject) {
        guard gate.isOpen(subject) else { return }
        gate.dismiss(subject)
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [subject.rawValue])
    }

    /// Panne qui s'avère ne pas en être une (plus aucune connexion nulle part, v34) : l'alerte est
    /// retirée, qu'elle soit déjà affichée ou encore retenue par son délai de grâce.
    func withdraw(_ subject: Notice.Subject) {
        let shown = gate.isOpen(subject)
        gate.dismiss(subject)
        if shown { UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [subject.rawValue]) }
    }

    private func deliver(_ notice: Notice) {
        let content = UNMutableNotificationContent()
        content.title = notice.title
        content.body = notice.body
        // Une mise à jour (estimation du retour) remplace sans faire de bruit.
        if notice.role == .opening { content.sound = .default }
        // Urgente : passe une Concentration qui autorise les notifications urgentes de Adeona.
        // Exige le droit `usernotifications.time-sensitive` (Adeona.entitlements).
        content.interruptionLevel = notice.urgent ? .timeSensitive : .active
        if notice.offersReturn { content.categoryIdentifier = Self.category }
        if notice.offersHomeExit {
            registerCategories()
            content.categoryIdentifier = Self.homeExitCategory
        }
        content.threadIdentifier = notice.subject.rawValue
        let request = UNNotificationRequest(identifier: notice.subject.rawValue, content: content, trigger: nil)
        journal?.log("notification (\(notice.subject.rawValue)) : \(notice.title) · \(notice.body)")
        let identifier = request.identifier
        UNUserNotificationCenter.current().add(request) { [weak self] error in
            Task { @MainActor in
                if let error {
                    self?.journal?.log("notification non envoyée : \(error.localizedDescription)")
                    return
                }
                // Diagnostic du 12/12 (envoyées sans erreur, jamais vues) : macOS l'a-t-il gardée ?
                // Une seconde d'attente : sondé tout de suite (< 100 ms), une notification urgente
                // affichée en bannière était dite « ABSENTE » (essai du 12/12, Concentration active).
                try? await Task.sleep(for: .seconds(1))
                let delivered = await UNUserNotificationCenter.current().deliveredNotifications()
                let kept = delivered.contains { $0.request.identifier == identifier }
                self?.journal?.log("notification (\(identifier)) : acceptée par macOS · \(kept ? "présente" : "ABSENTE") du centre de notifications")
            }
        }
    }

    // MARK: - UNUserNotificationCenterDelegate

    /// L'app de barre des menus est souvent « au premier plan » : sans ceci, macOS tairait la bannière.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        switch response.actionIdentifier {
        case Self.returnAction: await MainActor.run { self.onReturnNow?() }
        case Self.homeExitAction: await MainActor.run { self.onHomeExit?() }
        default: break
        }
    }
}
