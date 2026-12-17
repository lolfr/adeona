// SPDX-License-Identifier: AGPL-3.0-or-later
// Tests du masquage des interfaces qui ne sont pas des candidates (lignes fantômes vues le 30/11 :
// `en7` inactive en tête de liste, `nan0`, `anri0`).

import Testing
@testable import AdeonaCore

@Test func internalInterfacesAreAlwaysHidden() {
    for name in ["lo0", "utun8", "awdl0", "llw0", "nan0", "anpi1", "anri0", "ap1", "gif0", "stf0", "bridge0", "ipsec0", "pktap0"] {
        #expect(InterfaceVisibility.isHidden(bsdName: name, hasServiceName: true, isUsable: true), "\(name)")
    }
}

@Test func phantomInterfaceWithoutServiceIsHidden() {
    // L'`en7` du 30/11 : inactive, sans nom de service dans SystemConfiguration.
    #expect(InterfaceVisibility.isHidden(bsdName: "en7", hasServiceName: false, isUsable: false))
}

@Test func realInterfacesStayVisible() {
    #expect(!InterfaceVisibility.isHidden(bsdName: "en0", hasServiceName: true, isUsable: true), "Wi-Fi")
    #expect(!InterfaceVisibility.isHidden(bsdName: "en3", hasServiceName: true, isUsable: false),
            "iPhone branché sans partage : un service connu reste visible, grisé")
    #expect(!InterfaceVisibility.isHidden(bsdName: "en9", hasServiceName: false, isUsable: true),
            "sans nom mais utilisable : visible, plutôt qu'un lien qui marche et qu'on ne voit pas")
}

@Test func prefixMustBeFollowedByDigits() {
    // « en » n'est pas un préfixe interne, et un nom qui commence par « ap » n'est pas forcément `apN`.
    #expect(!InterfaceVisibility.isHidden(bsdName: "apple0", hasServiceName: true, isUsable: true))
    #expect(!InterfaceVisibility.isHidden(bsdName: "nan", hasServiceName: true, isUsable: true))
}
