// SPDX-License-Identifier: AGPL-3.0-or-later

import Testing
@testable import AdeonaCore

struct WgQuickFactsTests {
    @Test func parsesIPv4Config() {
        let config = """
        [Interface]
        PrivateKey = AAAA
        Address = 10.8.0.10/32

        [Peer]
        PublicKey = aHViLXB1YmxpYy1rZXktZm9yLXRoZS10ZXN0cy0wMDA=
        Endpoint = 203.0.113.7:51820   # hub
        AllowedIPs = 10.8.0.1/32
        PersistentKeepalive = 25
        """
        let facts = WgQuickFacts(config: config)
        #expect(facts == WgQuickFacts(endpoint: Endpoint(host: "203.0.113.7", port: 51820), tunnelHost: "10.8.0.1"))
    }

    @Test func parsesBracketedIPv6Endpoint() {
        #expect(Endpoint(parsing: "[2001:db8::25a]:51820") == Endpoint(host: "2001:db8::25a", port: 51820))
        #expect(Endpoint(parsing: "[2001:db8::25a]:51820")?.description == "[2001:db8::25a]:51820")
    }

    @Test func rejectsIPv6WithoutBrackets() {
        // Le piège vécu le 30/11 : un crochet oublié.
        #expect(Endpoint(parsing: "2001:db8::25a]:51820") == nil)
        #expect(Endpoint(parsing: "2001:db8::25a:51820") == nil)
    }

    @Test func takesFirstAllowedIP() {
        let facts = WgQuickFacts(config: "Endpoint = vps.example.org:443\nAllowedIPs = 10.8.0.1/32, 192.168.0.0/24")
        #expect(facts?.tunnelHost == "10.8.0.1")
        #expect(facts?.endpoint == Endpoint(host: "vps.example.org", port: 443))
    }

    @Test func nilWithoutEndpoint() {
        #expect(WgQuickFacts(config: "AllowedIPs = 10.8.0.1/32") == nil)
    }
}
