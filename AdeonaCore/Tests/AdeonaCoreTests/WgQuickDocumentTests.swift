// SPDX-License-Identifier: AGPL-3.0-or-later
// Tests de la configuration wg-quick éditable sans perte et du formulaire des réglages
// (consigne d'interface du 30/11, §6.4, étape 3). Les clés sont des vecteurs publics (RFC 7748).

import Foundation
import Testing
@testable import AdeonaCore

private let hub = "10.8.0.0/24"
// RFC 7748 §6.1 : clé privée d'Alice et sa clé publique.
private let alicePrivate = Data([0x77, 0x07, 0x6d, 0x0a, 0x73, 0x18, 0xa5, 0x7d, 0x3c, 0x16, 0xc1, 0x72, 0x51, 0xb2, 0x66, 0x45,
                                 0xdf, 0x4c, 0x2f, 0x87, 0xeb, 0xc0, 0x99, 0x2a, 0xb1, 0x77, 0xfb, 0xa5, 0x1d, 0xb9, 0x2c, 0x2a]).base64EncodedString()
private let alicePublic = Data([0x85, 0x20, 0xf0, 0x09, 0x89, 0x30, 0xa7, 0x54, 0x74, 0x8b, 0x7d, 0xdc, 0xb4, 0x3e, 0xf7, 0x5a,
                                0x0d, 0xbf, 0x3a, 0x0d, 0x26, 0x38, 0x1a, 0xf4, 0xeb, 0xa4, 0xa9, 0x8e, 0xaa, 0x9b, 0x4e, 0x6a]).base64EncodedString()
private let hubKey = Data(repeating: 7, count: 32).base64EncodedString()

private var sample: String {
    """
    # Config du Mac — ne pas partager
    [Interface]
    PrivateKey = \(alicePrivate)
    Address = 10.8.0.10/32
    MTU = 1280
    DNS = 192.168.0.10   # clé que le formulaire ne connaît pas

    [Peer]
    # VPS (hub)
    PublicKey = \(hubKey)
    Endpoint = 198.51.100.7:51820
    AllowedIPs = 10.8.0.1/32, 192.168.0.10/32  # hub puis maison
    PersistentKeepalive = 25

    [Peer]
    # second pair, jamais touché par le formulaire
    PublicKey = \(hubKey)
    AllowedIPs = 10.8.0.3/32
    """
}

// MARK: - Document

@Test func textIsUntouchedWithoutEdit() {
    #expect(WgQuickDocument(text: sample).text == sample)
    #expect(WgQuickDocument(text: "").text == "")
    #expect(WgQuickDocument(text: "n'importe quoi\n\n").text == "n'importe quoi\n\n")
}

@Test func readsValuesCaseInsensitivelyWithoutComments() {
    let document = WgQuickDocument(text: sample)
    #expect(document.value("address", in: "interface") == "10.8.0.10/32")
    #expect(document.value("DNS", in: "Interface") == "192.168.0.10")
    #expect(document.value("AllowedIPs", in: "Peer") == "10.8.0.1/32, 192.168.0.10/32", "premier pair, commentaire exclu")
    #expect(document.value("Endpoint", in: "Interface") == nil)
}

@Test func setRewritesOnlyItsLineAndKeepsTheComment() {
    var document = WgQuickDocument(text: sample)
    document.set("AllowedIPs", "10.8.0.1/32", in: "Peer")
    let expected = sample.replacingOccurrences(of: "AllowedIPs = 10.8.0.1/32, 192.168.0.10/32  # hub puis maison",
                                               with: "AllowedIPs = 10.8.0.1/32  # hub puis maison")
    #expect(document.text == expected)
    #expect(document.value("AllowedIPs", in: "Peer") == "10.8.0.1/32")
}

@Test func setAddsMissingKeyAfterTheLastEntryAndRemovesOnEmpty() {
    var document = WgQuickDocument(text: "[Interface]\nAddress = 10.8.0.10/32\n\n[Peer]\nPublicKey = \(hubKey)\n")
    document.set("MTU", "1280", in: "Interface")
    #expect(document.text == "[Interface]\nAddress = 10.8.0.10/32\nMTU = 1280\n\n[Peer]\nPublicKey = \(hubKey)\n")
    document.set("MTU", "", in: "Interface")
    #expect(document.text == "[Interface]\nAddress = 10.8.0.10/32\n\n[Peer]\nPublicKey = \(hubKey)\n")
    document.set("Absente", nil, in: "Interface")
    #expect(document.value("Absente", in: "Interface") == nil)
}

@Test func setCreatesAMissingSection() {
    var document = WgQuickDocument(text: "[Interface]\nAddress = 10.8.0.10/32\n")
    document.set("Endpoint", "198.51.100.7:51820", in: "Peer")
    #expect(document.text == "[Interface]\nAddress = 10.8.0.10/32\n\n[Peer]\nEndpoint = 198.51.100.7:51820")
}

// MARK: - Formulaire

@Test func roundTripTextFormTextIsLossless() {
    // Le critère de l'étape 3 : texte → formulaire → texte, sans rien perdre.
    var document = WgQuickDocument(text: sample)
    let form = TunnelForm(document: document, hubNetwork: hub)
    form.apply(to: &document)
    #expect(document.text == sample)
    #expect(TunnelForm(document: document, hubNetwork: hub) == form)
}

@Test func formSplitsHubAndSplitPrefixes() {
    let form = TunnelForm(document: WgQuickDocument(text: sample), hubNetwork: hub)
    #expect(form.address == "10.8.0.10/32")
    #expect(form.mtu == "1280")
    #expect(form.endpoint == "198.51.100.7:51820")
    #expect(form.keepalive == "25")
    #expect(form.hubPrefixes == ["10.8.0.1/32"])
    #expect(form.splitPrefixes == ["192.168.0.10/32"])
    #expect(form.problems(hubNetwork: hub).isEmpty)
}

@Test func editingOneFieldChangesOnlyThatLine() {
    var document = WgQuickDocument(text: sample)
    var form = TunnelForm(document: document, hubNetwork: hub)
    form.splitPrefixes.append("192.168.0.11/32")
    form.mtu = "1380"
    form.apply(to: &document)
    let expected = sample
        .replacingOccurrences(of: "MTU = 1280", with: "MTU = 1380")
        .replacingOccurrences(of: "AllowedIPs = 10.8.0.1/32, 192.168.0.10/32  # hub puis maison",
                              with: "AllowedIPs = 10.8.0.1/32, 192.168.0.10/32, 192.168.0.11/32  # hub puis maison")
    #expect(document.text == expected, "commentaires, DNS et second pair intacts")
}

@Test func hubPrefixIsAlwaysWrittenFirst() {
    // La bascule gardée lit l'adresse du hub dans le PREMIER préfixe (WgQuickFacts).
    var document = WgQuickDocument(text: "[Interface]\nAddress = 10.8.0.10/32\n[Peer]\nAllowedIPs = 192.168.0.10/32, 10.8.0.1/32\nEndpoint = 198.51.100.7:51820")
    var form = TunnelForm(document: document, hubNetwork: hub)
    #expect(form.hubPrefixes == ["10.8.0.1/32"])
    form.splitPrefixes.append("192.168.0.11/32")
    form.apply(to: &document)
    #expect(document.value("AllowedIPs", in: "Peer") == "10.8.0.1/32, 192.168.0.10/32, 192.168.0.11/32")
    #expect(WgQuickFacts(config: document.text)?.tunnelHost == "10.8.0.1")
}

@Test func slashZeroIsRefusedWithItsMessage() {
    #expect(TunnelForm.splitPrefixProblem("0.0.0.0/0", hubNetwork: hub) == "Un préfixe en /0 est refusé : le tunnel n'est pas une sortie Internet.")
    #expect(TunnelForm.splitPrefixProblem("::/0", hubNetwork: hub) == TunnelForm.fullTunnelRefusal)
    #expect(TunnelForm.splitPrefixProblem("192.168.0.10/32", hubNetwork: hub) == nil)
    #expect(TunnelForm.splitPrefixProblem("192.168.0.11", hubNetwork: hub) == nil, "sans masque : /32")
    #expect(TunnelForm.splitPrefixProblem("fd00::1/64", hubNetwork: hub) == nil)
    #expect(TunnelForm.splitPrefixProblem("pas une adresse", hubNetwork: hub)?.contains("illisible") == true)
    #expect(TunnelForm.splitPrefixProblem("192.168.0.10/33", hubNetwork: hub)?.contains("illisible") == true)
    #expect(TunnelForm.splitPrefixProblem("10.8.0.7/32", hubNetwork: hub)?.contains("réseau du hub") == true)
    #expect(TunnelForm.splitPrefixProblem("192.168.0.10/32", hubNetwork: hub, existing: ["192.168.0.10"])?.contains("déjà") == true)
}

@Test func formProblemsAreNamed() {
    var form = TunnelForm(document: WgQuickDocument(text: sample), hubNetwork: hub)
    form.privateKey = "trop court"
    form.endpoint = "sans port"
    form.hubPrefixes = []
    form.splitPrefixes = ["0.0.0.0/0"]
    form.mtu = "12"
    let problems = form.problems(hubNetwork: hub)
    #expect(problems.count == 5)
    #expect(problems.contains(TunnelForm.fullTunnelRefusal))
    #expect(problems.contains { $0.contains("Clé privée") })
    #expect(problems.contains { $0.contains("Endpoint") })
}

// MARK: - Préfixes et clés

@Test func prefixParsingAndContainment() {
    let hubNetwork = IPPrefix(hub)!
    #expect(IPPrefix("10.8.0.1/32")!.isInside(hubNetwork))
    #expect(IPPrefix("10.8.0.0/24")!.isInside(hubNetwork))
    #expect(!IPPrefix("10.8.0.0/23")!.isInside(hubNetwork), "plus large que le hub")
    #expect(!IPPrefix("192.168.0.10/32")!.isInside(hubNetwork))
    #expect(!IPPrefix("fd00::1/128")!.isInside(hubNetwork))
    #expect(IPPrefix("192.168.0.10")?.text == "192.168.0.10/32")
    #expect(IPPrefix("") == nil)
    #expect(IPPrefix("10.8.0.1/") == nil)
}

@Test func publicKeyDerivationMatchesRfc7748() {
    #expect(WgKeys.publicKey(fromPrivate: alicePrivate) == alicePublic)
    #expect(WgKeys.publicKey(fromPrivate: "pas une clé") == nil)
    #expect(WgKeys.isKey(alicePublic))
    #expect(!WgKeys.isKey("YWJj"))
    let fresh = WgKeys.generatePrivateKey()
    #expect(WgKeys.isKey(fresh))
    #expect(WgKeys.publicKey(fromPrivate: fresh) != nil)
    #expect(WgKeys.generatePrivateKey() != fresh)
}
