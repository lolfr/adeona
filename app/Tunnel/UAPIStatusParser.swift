// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — spike zéro. Lecture de la configuration runtime WireGuard (format UAPI `get=1`).

import Foundation

enum UAPIStatusParser {
    /// Parses the first peer of a UAPI runtime dump into a `TunnelStatus`.
    /// The spike has a single peer (the VPS), so the first `public_key=` block is the one.
    static func parse(_ uapi: String, utunName: String?, boundIfIndex: UInt32, backendVersion: String) -> TunnelStatus {
        var status = TunnelStatus(
            utunName: utunName,
            boundIfIndex: boundIfIndex,
            backendVersion: backendVersion,
            rxBytes: 0,
            txBytes: 0
        )
        var inFirstPeer = false
        var sawPeer = false
        for line in uapi.split(whereSeparator: \.isNewline) {
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq]
            let value = String(line[line.index(after: eq)...])
            switch key {
            case "public_key":
                if sawPeer { inFirstPeer = false; continue }
                sawPeer = true
                inFirstPeer = true
                status.peerPublicKey = base64(fromHex: value)
            case "endpoint" where inFirstPeer:
                status.endpoint = value
            case "last_handshake_time_sec" where inFirstPeer:
                status.lastHandshakeEpoch = TimeInterval(value)
            case "rx_bytes" where inFirstPeer:
                status.rxBytes = UInt64(value) ?? 0
            case "tx_bytes" where inFirstPeer:
                status.txBytes = UInt64(value) ?? 0
            default:
                continue
            }
        }
        return status
    }

    private static func base64(fromHex hex: String) -> String? {
        var data = Data(capacity: hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            guard let next = hex.index(index, offsetBy: 2, limitedBy: hex.endIndex),
                  let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        return data.base64EncodedString()
    }
}
