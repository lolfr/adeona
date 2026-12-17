// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — sonde TCP : « ce service accepte-t-il une connexion ? ». Sert au verdict (F8,
// cadrage du 08/12, V5) pour mesurer un service de la maison comme le fait la sonde du VPS.
// Sans privilège ; la table de routage décide du chemin (tunnel, ou LAN quand on est à la maison).

import Darwin
import Foundation

public enum DarwinTcpProbe {
    /// Ouvre puis referme une connexion TCP. Bloquant, au plus `timeout`.
    public static func connects(host: String, port: UInt16, timeout: Duration) -> Bool {
        guard let address = SocketAddress(host: host, port: port) else { return false }
        let fd = socket(address.family, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        let flags = fcntl(fd, F_GETFL, 0)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { return false }

        let rc = address.withSockaddr { connect(fd, $0, $1) }
        if rc == 0 { return true }
        guard errno == EINPROGRESS else { return false }

        var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let milliseconds = Int32(max(1, min(timeout.milliseconds, 60_000)))
        guard poll(&descriptor, 1, milliseconds) == 1 else { return false }
        var failure: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &failure, &length) == 0 else { return false }
        return failure == 0
    }
}
