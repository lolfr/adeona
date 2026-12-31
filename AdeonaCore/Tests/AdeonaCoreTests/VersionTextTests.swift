// SPDX-License-Identifier: AGPL-3.0-or-later
// Ligne de version de l'onglet Général : app, extension en service, extension embarquée.

import Foundation
import Testing
@testable import AdeonaCore

private func v(_ version: String?, _ build: String) -> BundleVersion { BundleVersion(version: version, build: build)! }

@Test func versionLineWhenEverythingMatches() {
    let line = VersionText.line(app: v("0.1.0", "27"), running: v("0.1.0", "27"), embedded: v("0.1.0", "27"))
    #expect(line == "Adeona 0.1.0 (27) · Extension 0.1.0 (27)")
}

@Test func versionLineFallsBackToTheEmbeddedExtension() {
    let line = VersionText.line(app: v("0.1.0", "27"), running: nil, embedded: v("0.1.0", "27"))
    #expect(line == "Adeona 0.1.0 (27) · Extension 0.1.0 (27) embarquée")
}

@Test func versionLineFlagsAnOlderRunningExtension() {
    // Extension 26 et antérieures : le build seul.
    #expect(VersionText.line(app: v("0.1.0", "27"), running: v(nil, "24"), embedded: v("0.1.0", "27"))
            == "Adeona 0.1.0 (27) · Extension (24) en service, 0.1.0 (27) embarquée")
    // Même version courte : le build suffit pour l'embarquée.
    #expect(VersionText.line(app: v("0.1.0", "28"), running: v("0.1.0", "27"), embedded: v("0.1.0", "28"))
            == "Adeona 0.1.0 (28) · Extension 0.1.0 (27) en service, (28) embarquée")
    #expect(VersionText.line(app: nil, running: v("0.1.0", "27"), embedded: v("0.2.0", "30"))
            == "Extension 0.1.0 (27) en service, 0.2.0 (30) embarquée")
    // Un build seul égal à celui de l'embarquée : pas d'écart, la version courte vient de l'embarquée.
    #expect(VersionText.line(app: nil, running: v(nil, "27"), embedded: v("0.1.0", "27")) == "Extension 0.1.0 (27)")
}

@Test func versionWithoutBuildIsIgnored() {
    #expect(BundleVersion(version: "0.1.0", build: nil) == nil)
    #expect(BundleVersion(version: "0.1.0", build: "") == nil)
    #expect(VersionText.line(app: v("0.1.0", "27"), running: nil, embedded: nil) == "Adeona 0.1.0 (27)")
}
