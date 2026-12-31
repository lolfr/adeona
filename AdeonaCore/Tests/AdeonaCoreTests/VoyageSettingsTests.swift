// SPDX-License-Identifier: AGPL-3.0-or-later
// Défaut : mode Voyage suspendu à la maison, DNS du hub resté en place.

import Testing
@testable import AdeonaCore

@Test func noVoyageSettingsOnceHomeIsRecognized() {
    #expect(VoyageSettings.voyageBuild(on: true, homeRecognized: false))
    // Extinction en cours (`on` encore vrai) : la maison est prouvée, plus de réglages du mode.
    #expect(!VoyageSettings.voyageBuild(on: true, homeRecognized: true))
    #expect(!VoyageSettings.voyageBuild(on: false, homeRecognized: false))
    #expect(!VoyageSettings.voyageBuild(on: false, homeRecognized: true))
}

@Test func resolversAreClearedWhenTheNewSettingsHaveNone() {
    #expect(VoyageSettings.clearsFirst(hadDNS: true, willHaveDNS: false))
    #expect(!VoyageSettings.clearsFirst(hadDNS: true, willHaveDNS: true))
    #expect(!VoyageSettings.clearsFirst(hadDNS: false, willHaveDNS: false))
    #expect(!VoyageSettings.clearsFirst(hadDNS: false, willHaveDNS: true))
}
