// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — sondes réelles de la bascule, sur les sockets BSD de macOS, sans privilège :
// - route : socket UDP liée à l'interface (IP_BOUND_IF / IPV6_BOUND_IF), connect() vers l'endpoint ;
//   sur UDP, connect() fait la recherche de route sans rien émettre ;
// - écho : socket ICMP non privilégiée (SOCK_DGRAM), liée à l'interface si demandé.

import Darwin
import Foundation

// netinet/in.h et netinet6/in6.h : constantes non garanties par le module Darwin de Swift.
let ipBoundIf: Int32 = 25
let ipv6BoundIf: Int32 = 125

/// Adresse de socket résolue (IPv4 ou IPv6).
struct SocketAddress {
    var storage = sockaddr_storage()
    var length: socklen_t = 0

    var family: Int32 { Int32(storage.ss_family) }

    init?(host: String, port: UInt16) {
        // Une adresse écrite en chiffres est construite telle quelle, SANS getaddrinfo. Quand
        // l'interface principale est sur un réseau IPv6 seul avec NAT64 (partage d'un iPhone),
        // getaddrinfo fabrique une adresse IPv6 de traduction à partir d'une IPv4 littérale ; une
        // sonde liée à une AUTRE interface vise alors une adresse que seul ce réseau sait traduire.
        // Cause probable des refus du retour au Wi-Fi : « pas de route » le 30/11 (Wi-Fi sans
        // IPv6), « 3 échos sans réponse » le 02/12 (Wi-Fi avec IPv6).
        if let literal = SocketAddress(literal: host, port: port) {
            self = literal
            return
        }
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_DGRAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &result) == 0, let info = result else { return nil }
        defer { freeaddrinfo(result) }
        guard let addr = info.pointee.ai_addr else { return nil }
        let count = Int(info.pointee.ai_addrlen)
        withUnsafeMutableBytes(of: &storage) { destination in
            destination.copyMemory(from: UnsafeRawBufferPointer(start: addr, count: count))
        }
        length = info.pointee.ai_addrlen
    }

    /// Adresse IPv4 ou IPv6 écrite en chiffres ; `nil` pour un nom.
    init?(literal host: String, port: UInt16) {
        var v4 = sockaddr_in()
        if inet_pton(AF_INET, host, &v4.sin_addr) == 1 {
            v4.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            v4.sin_family = sa_family_t(AF_INET)
            v4.sin_port = port.bigEndian
            withUnsafeBytes(of: v4) { source in
                withUnsafeMutableBytes(of: &storage) { $0.copyMemory(from: source) }
            }
            length = socklen_t(MemoryLayout<sockaddr_in>.size)
            return
        }
        var v6 = sockaddr_in6()
        if inet_pton(AF_INET6, host, &v6.sin6_addr) == 1 {
            v6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            v6.sin6_family = sa_family_t(AF_INET6)
            v6.sin6_port = port.bigEndian
            withUnsafeBytes(of: v6) { source in
                withUnsafeMutableBytes(of: &storage) { $0.copyMemory(from: source) }
            }
            length = socklen_t(MemoryLayout<sockaddr_in6>.size)
            return
        }
        return nil
    }

    func withSockaddr<R>(_ body: (UnsafePointer<sockaddr>, socklen_t) -> R) -> R {
        var copy = storage
        return withUnsafePointer(to: &copy) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, length) }
        }
    }
}

/// Lie une socket à une interface. Rend 0 ou l'errno (ENXIO : index inexistant).
func bindSocket(_ fd: Int32, family: Int32, toInterface index: UInt32) -> Int32 {
    var value = Int32(bitPattern: index)
    let level = family == AF_INET6 ? IPPROTO_IPV6 : IPPROTO_IP
    let option = family == AF_INET6 ? ipv6BoundIf : ipBoundIf
    let rc = setsockopt(fd, level, option, &value, socklen_t(MemoryLayout<Int32>.size))
    return rc == 0 ? 0 : errno
}

public struct DarwinRouteProbe: RouteProbing {
    public init() {}

    public func check(endpoint: Endpoint, interfaceIndex: UInt32) async -> RouteCheck {
        let host = endpoint.host
        let port = endpoint.port
        return await Task.detached { Self.blockingCheck(host: host, port: port, interfaceIndex: interfaceIndex) }.value
    }

    nonisolated static func blockingCheck(host: String, port: UInt16, interfaceIndex: UInt32) -> RouteCheck {
        guard let address = SocketAddress(host: host, port: port) else {
            return .failed("adresse \(host) non résolue")
        }
        let fd = socket(address.family, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return .failed("socket : errno \(errno)") }
        defer { close(fd) }
        let bindError = bindSocket(fd, family: address.family, toInterface: interfaceIndex)
        if bindError != 0 { return .unreachable(errno: bindError) }
        let rc = address.withSockaddr { connect(fd, $0, $1) }
        return rc == 0 ? .ok : .unreachable(errno: errno)
    }
}

public struct DarwinEchoProbe: EchoProbing {
    public init() {}

    public func echo(to host: String, interfaceIndex: UInt32?, timeout: Duration) async -> Double? {
        await Task.detached { Self.blockingEcho(host: host, interfaceIndex: interfaceIndex, timeout: timeout) }.value
    }

    /// Un écho ICMP (ou ICMPv6) ; la réponse est reconnue au jeton aléatoire de la charge utile.
    nonisolated static func blockingEcho(host: String, interfaceIndex: UInt32?, timeout: Duration) -> Double? {
        diagnosedEcho(host: host, interfaceIndex: interfaceIndex, timeout: timeout).rttMs
    }

    /// Le même écho, avec l'étape qui a échoué : « socket », « liaison », « envoi », « réception »
    /// (avec l'errno) ou « sans réponse ». Sert à l'essai de faisabilité dans l'extension, dont le
    /// bac à sable peut refuser la socket elle-même.
    public nonisolated static func diagnosedEcho(host: String, interfaceIndex: UInt32?, timeout: Duration) -> EchoDiagnosis {
        func failed(_ step: String, _ code: Int32? = nil) -> EchoDiagnosis {
            EchoDiagnosis(rttMs: nil, failure: code.map { "\(step) : errno \($0) (\(String(cString: strerror($0))))" } ?? step)
        }
        guard let address = SocketAddress(host: host, port: 0) else { return failed("adresse \(host) non résolue") }
        let isV6 = address.family == AF_INET6
        let fd = socket(address.family, SOCK_DGRAM, isV6 ? IPPROTO_ICMPV6 : IPPROTO_ICMP)
        guard fd >= 0 else { return failed("socket", errno) }
        defer { close(fd) }
        if let interfaceIndex, interfaceIndex != 0 {
            let bindError = bindSocket(fd, family: address.family, toInterface: interfaceIndex)
            if bindError != 0 { return failed("liaison", bindError) }
        }

        let token = (0..<8).map { _ in UInt8.random(in: 0...255) }
        let sequence = UInt16.random(in: 0...UInt16.max)
        // Identifiant aléatoire par écho : plusieurs échos partent en parallèle (pré-vol, vérification)
        // et rien ne garantit que le noyau ne démultiplexe pas les réponses selon l'identifiant.
        let identifier = UInt16.random(in: 0...UInt16.max)
        var packet = [UInt8](repeating: 0, count: 24)
        packet[0] = isV6 ? 128 : 8                  // echo request
        packet[4] = UInt8(identifier >> 8); packet[5] = UInt8(identifier & 0xFF)
        packet[6] = UInt8(sequence >> 8); packet[7] = UInt8(sequence & 0xFF)
        packet.replaceSubrange(8..<16, with: token)
        if !isV6 {                                  // ICMPv6 : somme de contrôle posée par le noyau
            let sum = icmpChecksum(packet)
            packet[2] = UInt8(sum >> 8); packet[3] = UInt8(sum & 0xFF)
        }

        let start = ContinuousClock.now
        let deadline = start + timeout
        let sent = packet.withUnsafeBytes { bytes in
            address.withSockaddr { sendto(fd, bytes.baseAddress, bytes.count, 0, $0, $1) }
        }
        guard sent == packet.count else { return failed("envoi", errno) }

        var buffer = [UInt8](repeating: 0, count: 1500)
        while true {
            let remaining = deadline - ContinuousClock.now
            guard remaining > .zero else { return failed("sans réponse") }
            let micros = max(1000, Int(remaining.milliseconds * 1000))
            var tv = timeval(tv_sec: micros / 1_000_000, tv_usec: Int32(micros % 1_000_000))
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            let n = buffer.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
            if n < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                return failed("réception", errno)
            }
            // macOS rend l'en-tête IPv4 devant le message ICMP sur une socket SOCK_DGRAM.
            var offset = 0
            if !isV6, n >= 20, buffer[0] >> 4 == 4 { offset = Int(buffer[0] & 0x0F) * 4 }
            guard n - offset >= 16 else { continue }
            guard buffer[offset] == (isV6 ? 129 : 0) else { continue }   // echo reply
            if Array(buffer[(offset + 8)..<(offset + 16)]) == token {
                return EchoDiagnosis(rttMs: (ContinuousClock.now - start).milliseconds, failure: nil)
            }
        }
    }
}

/// Issue d'un écho : son RTT, ou l'étape qui a échoué.
public struct EchoDiagnosis: Sendable, Equatable {
    public var rttMs: Double?
    public var failure: String?

    public init(rttMs: Double?, failure: String?) {
        self.rttMs = rttMs
        self.failure = failure
    }
}

/// Somme de contrôle Internet (RFC 1071).
func icmpChecksum(_ bytes: [UInt8]) -> UInt16 {
    var sum: UInt32 = 0
    var i = 0
    while i + 1 < bytes.count {
        sum += UInt32(bytes[i]) << 8 | UInt32(bytes[i + 1])
        i += 2
    }
    if i < bytes.count { sum += UInt32(bytes[i]) << 8 }
    while sum >> 16 != 0 { sum = (sum & 0xFFFF) + (sum >> 16) }
    return ~UInt16(truncatingIfNeeded: sum)
}

/// Compteur d'octets sortants d'une interface (`getifaddrs`, entrée AF_LINK, `if_data.ifi_obytes`,
/// 32 bits côté noyau : TunnelEchoVerifier gère le passage par zéro). Sans privilège.
public struct DarwinInterfaceCounters: InterfaceTrafficProbing {
    public init() {}

    public func outputBytes(interfaceIndex: UInt32) async -> UInt64? {
        Self.read(interfaceIndex: interfaceIndex)
    }

    nonisolated static func read(interfaceIndex: UInt32) -> UInt64? {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let head = first else { return nil }
        defer { freeifaddrs(first) }
        for entry in sequence(first: head, next: { $0.pointee.ifa_next }) {
            guard let addr = entry.pointee.ifa_addr, Int32(addr.pointee.sa_family) == AF_LINK,
                  let data = entry.pointee.ifa_data,
                  if_nametoindex(entry.pointee.ifa_name) == interfaceIndex else { continue }
            return UInt64(data.assumingMemoryBound(to: if_data.self).pointee.ifi_obytes)
        }
        return nil
    }
}
