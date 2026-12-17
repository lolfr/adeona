// SPDX-License-Identifier: AGPL-3.0-or-later
// Notifications (cadrage du 12/12) : textes et garde-fou contre le bruit.

import Foundation
import Testing
@testable import AdeonaCore

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

@Test func aFallbackWithoutTheUsualLinkPromisesNoButton() {
    let notice = NoticeText.fallback(carrierName: "USB iPhone", metered: true, preferredName: nil, estimate: nil)
    #expect(notice.title == "Connexion de secours")
    #expect(notice.body == "Le tunnel passe par « USB iPhone », au forfait. Retour automatique une à deux minutes après celui de la connexion habituelle, ou à la main depuis le menu.")
    #expect(!notice.offersReturn)
}

@Test func aFallbackWithTheUsualLinkBackGivesTheEstimateAndTheButton() {
    let notice = NoticeText.fallback(carrierName: "USB iPhone", metered: true, preferredName: "Wi-Fi", estimate: 70, role: .update)
    #expect(notice.body == "Le tunnel passe par « USB iPhone », au forfait. Retour automatique sur « Wi-Fi » dans 1 min environ, ou tout de suite avec « Revenir maintenant ».")
    #expect(notice.offersReturn)
    #expect(notice.role == .update)
    #expect(NoticeText.delay(5) == "dans quelques secondes")
    #expect(NoticeText.delay(150) == "dans 3 min environ")
    #expect(NoticeText.delay(40) == "dans moins d'une minute")
    #expect(NoticeText.delay(55) == "dans 1 min environ")
}

@Test func aFreeBackupIsNotCalledMetered() {
    let notice = NoticeText.fallback(carrierName: "Wi-Fi", metered: false, preferredName: nil, estimate: nil)
    #expect(!notice.body.contains("forfait"))
}

@Test func openingThenClosingShowsBoth() {
    var gate = NoticeGate()
    #expect(gate.submit(NoticeText.fallback(carrierName: "iPhone", metered: true, preferredName: nil, estimate: nil), now: t0) != nil)
    #expect(gate.isOpen(.connection))
    #expect(gate.submit(NoticeText.returned(targetName: "Wi-Fi"), now: t0.addingTimeInterval(90)) != nil)
    #expect(!gate.isOpen(.connection))
}

@Test func aClosingWithNothingOpenSaysNothing() {
    var gate = NoticeGate()
    #expect(gate.submit(NoticeText.tunnelBack(viaName: "Wi-Fi"), now: t0) == nil)
    #expect(gate.submit(NoticeText.relayBack(), now: t0) == nil)
}

@Test func onlyOneUpdatePerEpisode() {
    var gate = NoticeGate()
    _ = gate.submit(NoticeText.fallback(carrierName: "iPhone", metered: true, preferredName: nil, estimate: nil), now: t0)
    let update = NoticeText.fallback(carrierName: "iPhone", metered: true, preferredName: "Wi-Fi", estimate: 60, role: .update)
    #expect(gate.submit(update, now: t0.addingTimeInterval(10)) != nil)
    #expect(gate.submit(update, now: t0.addingTimeInterval(12)) == nil)
}

@Test func anUpdateWithoutAnOpenEpisodeIsDropped() {
    var gate = NoticeGate()
    let update = NoticeText.fallback(carrierName: "iPhone", metered: true, preferredName: "Wi-Fi", estimate: 60, role: .update)
    #expect(gate.submit(update, now: t0) == nil)
}

/// Wi-Fi instable : quatre allers-retours en trois minutes ne font pas huit notifications.
@Test func aFlappingLinkIsHeldThenDroppedWhenItSettles() {
    var gate = NoticeGate()
    let fallback = NoticeText.fallback(carrierName: "iPhone", metered: true, preferredName: nil, estimate: nil)
    let back = NoticeText.returned(targetName: "Wi-Fi")
    var shown = 0
    for cycle in 0..<4 {
        let at = Double(cycle) * 45
        if gate.submit(fallback, now: t0.addingTimeInterval(at)) != nil { shown += 1 }
        if gate.submit(back, now: t0.addingTimeInterval(at + 20)) != nil { shown += 1 }
    }
    #expect(shown == 2)
    #expect(gate.due(now: t0.addingTimeInterval(600)).isEmpty)
}

@Test func aHeldFallbackIsShownWhenTheWindowEnds() {
    var gate = NoticeGate()
    let fallback = NoticeText.fallback(carrierName: "iPhone", metered: true, preferredName: nil, estimate: nil)
    _ = gate.submit(fallback, now: t0)
    _ = gate.submit(NoticeText.returned(targetName: "Wi-Fi"), now: t0.addingTimeInterval(30))
    #expect(gate.submit(fallback, now: t0.addingTimeInterval(60)) == nil)
    #expect(gate.due(now: t0.addingTimeInterval(299)).isEmpty)
    let late = gate.due(now: t0.addingTimeInterval(300))
    #expect(late == [fallback])
    #expect(gate.isOpen(.connection))
}

@Test func subjectsAreIndependent() {
    var gate = NoticeGate()
    #expect(gate.submit(NoticeText.relayDown(), now: t0) != nil)
    #expect(gate.submit(NoticeText.tunnelDown(), now: t0) == nil)           // délai de 10 s
    #expect(gate.due(now: t0.addingTimeInterval(10)).map(\.title) == ["Tunnel en panne"])
    #expect(gate.submit(NoticeText.tunnelBack(viaName: nil), now: t0.addingTimeInterval(15)) != nil)
    #expect(gate.isOpen(.relay))
}

/// Retour à la main : l'épisode se ferme en silence, et le repli suivant alerte de nouveau.
@Test func aDismissedEpisodeLetsTheNextFallbackAlert() {
    var gate = NoticeGate()
    let fallback = NoticeText.fallback(carrierName: "iPhone", metered: true, preferredName: nil, estimate: nil)
    _ = gate.submit(fallback, now: t0)
    gate.dismiss(.connection)
    #expect(!gate.isOpen(.connection))
    #expect(gate.submit(NoticeText.returned(targetName: "Wi-Fi"), now: t0.addingTimeInterval(10)) == nil)
    #expect(gate.submit(fallback, now: t0.addingTimeInterval(3600))?.role == .opening)
}

@Test func aRepeatedOutageIsSaidOnceAndStillClosed() {
    var gate = NoticeGate()
    #expect(gate.submit(NoticeText.tunnelDown(), now: t0) == nil)
    #expect(gate.due(now: t0.addingTimeInterval(10)).count == 1)
    #expect(gate.submit(NoticeText.tunnelDown(), now: t0.addingTimeInterval(20)) == nil)
    #expect(gate.submit(NoticeText.tunnelBack(viaName: "Wi-Fi"), now: t0.addingTimeInterval(40)) != nil)
}

/// Demande du 14/12 : 2 s sans tunnel en changeant de réseau ne font aucune notification.
@Test func aShortOutageIsNeverAnnounced() {
    var gate = NoticeGate()
    #expect(gate.submit(NoticeText.tunnelDown(), now: t0) == nil)
    #expect(gate.due(now: t0.addingTimeInterval(9)).isEmpty)
    #expect(gate.submit(NoticeText.tunnelBack(viaName: "Wi-Fi"), now: t0.addingTimeInterval(2)) == nil)
    #expect(gate.due(now: t0.addingTimeInterval(60)).isEmpty)
    #expect(!gate.isOpen(.tunnel))
}

@Test func anOutageReportedTwiceKeepsItsFirstDeadline() {
    var gate = NoticeGate()
    _ = gate.submit(NoticeText.tunnelDown(), now: t0)
    #expect(gate.submit(NoticeText.tunnelDown(), now: t0.addingTimeInterval(8)) == nil)
    #expect(gate.due(now: t0.addingTimeInterval(10)).count == 1)
    #expect(gate.isOpen(.tunnel))
}

/// Repli Wi-Fi → iPhone, puis iPhone → routeur : le texte affiché change, sans nouvelle alerte.
@Test func aSecondFallbackReplacesTheShownOneSilently() {
    var gate = NoticeGate()
    _ = gate.submit(NoticeText.fallback(carrierName: "iPhone", metered: true, preferredName: nil, estimate: nil), now: t0)
    let second = gate.submit(NoticeText.fallback(carrierName: "Routeur 5G", metered: true, preferredName: nil, estimate: nil),
                             now: t0.addingTimeInterval(30))
    #expect(second?.role == .update)
    #expect(second?.body.contains("Routeur 5G") == true)
    #expect(gate.submit(NoticeText.returned(targetName: "Wi-Fi"), now: t0.addingTimeInterval(60)) != nil)
}

/// Demande du 12/12 : une Concentration qui autorise les notifications urgentes laisse passer ce
/// qui demande d'agir maintenant, et seulement ça.
@Test func onlyWhatNeedsActionNowIsUrgent() {
    #expect(NoticeText.fallback(carrierName: "USB iPhone", metered: true, preferredName: nil, estimate: nil).urgent)
    #expect(NoticeText.fallback(carrierName: "USB iPhone", metered: true, preferredName: "Wi-Fi", estimate: 60, role: .update).urgent)
    #expect(!NoticeText.fallback(carrierName: "Wi-Fi", metered: false, preferredName: nil, estimate: nil).urgent)
    #expect(NoticeText.tunnelDown().urgent)
    #expect(NoticeText.relayDown().urgent)
    #expect(!NoticeText.returned(targetName: "Wi-Fi").urgent)
    #expect(!NoticeText.tunnelBack(viaName: nil).urgent)
    #expect(!NoticeText.relayBack().urgent)
}

@Test func aSilentReplacementKeepsTheUrgency() {
    var gate = NoticeGate()
    _ = gate.submit(NoticeText.fallback(carrierName: "Wi-Fi", metered: false, preferredName: nil, estimate: nil), now: t0)
    let second = gate.submit(NoticeText.fallback(carrierName: "USB iPhone", metered: true, preferredName: nil, estimate: nil),
                             now: t0.addingTimeInterval(30))
    #expect(second?.role == .update)
    #expect(second?.urgent == true)
}

// MARK: - Entre deux connexions au forfait (essai du 15/12 : routeur → partage de l'iPhone)

@Test func aMoveBetweenTwoPaidLinksIsNotAReturn() {
    let fallback = NoticeText.fallback(carrierName: "Routeur", metered: true, preferredName: "Wi-Fi iPhone",
                                       estimate: 60, preferredMetered: true, role: .update)
    #expect(fallback.title == "Connexion de secours")
    #expect(fallback.body.contains("Passage automatique sur « Wi-Fi iPhone », au forfait lui aussi"))
    #expect(!fallback.body.contains("Retour automatique sur"))
    let moved = NoticeText.returned(targetName: "Wi-Fi iPhone", metered: true)
    #expect(moved.title == "Connexion de secours" && moved.role == .update && !moved.urgent)
    #expect(!moved.body.contains("de retour"))
    // Vers une connexion gratuite, c'est toujours la fin du secours.
    let back = NoticeText.returned(targetName: "Wi-Fi")
    #expect(back.title == "Connexion habituelle" && back.role == .closing)
}
