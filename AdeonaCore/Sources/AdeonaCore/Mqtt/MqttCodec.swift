// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — MQTT 3.1.1, la part qu'il faut pour S'ABONNER (F8 lot 3, cadrage du 08/12, V2 :
// un petit client écrit ici, sans dépendance, plutôt qu'une bibliothèque ou une passerelle HTTP).
//
// Ce fichier ne fait que les octets : fabriquer CONNECT, SUBSCRIBE, PUBACK, PINGREQ, DISCONNECT ;
// découper et lire ce que le broker renvoie (CONNACK, SUBACK, PUBLISH, PINGRESP). Aucune socket,
// aucune horloge : tout se teste sans réseau. La connexion (TLS, certificat client) vit dans l'app.
// Publier n'est pas fait : le Mac lit les sondes, il ne publie rien (droit en lecture seule, V3).

import Foundation

/// Ce que le broker envoie.
public enum MqttPacket: Sendable, Equatable {
    /// `returnCode` 0 = connexion acceptée ; 4 = identifiants refusés, 5 = non autorisé.
    case connack(sessionPresent: Bool, returnCode: UInt8)
    /// `packetId` présent seulement en QoS 1 ou 2 : il faut alors accuser réception (PUBACK).
    case publish(topic: String, payload: Data, qos: UInt8, retain: Bool, packetId: UInt16?)
    /// Un code par sujet demandé ; 0x80 = abonnement refusé (ACL).
    case suback(packetId: UInt16, returnCodes: [UInt8])
    case pingresp
    /// Paquet d'un autre type, ignoré (un abonné n'en attend pas d'autre).
    case other(type: UInt8)
}

public enum MqttError: Error, Equatable, Sendable {
    /// Longueur restante sur plus de 4 octets, ou paquet plus court que ce qu'il annonce.
    case malformed(String)
    /// Paquet annoncé plus gros que la limite du décodeur.
    case tooLarge(Int)
}

public enum MqttEncoder {
    /// CONNECT sans identifiant ni mot de passe (l'identité est le certificat client), session
    /// propre : le broker renvoie les messages retenus à chaque abonnement.
    public static func connect(clientId: String, keepAlive: UInt16) -> Data {
        var body: [UInt8] = []
        body += string("MQTT")
        body.append(4)        // niveau de protocole : 3.1.1
        body.append(0x02)     // drapeaux : clean session seul
        body += uint16(keepAlive)
        body += string(clientId)
        return packet(header: 0x10, body: body)
    }

    public static func subscribe(packetId: UInt16, topics: [String], qos: UInt8 = 0) -> Data {
        var body = uint16(packetId)
        for topic in topics {
            body += string(topic)
            body.append(min(qos, 1))
        }
        return packet(header: 0x82, body: body)
    }

    public static func puback(packetId: UInt16) -> Data {
        packet(header: 0x40, body: uint16(packetId))
    }

    public static let pingreq = Data([0xC0, 0x00])
    public static let disconnect = Data([0xE0, 0x00])

    static func packet(header: UInt8, body: [UInt8]) -> Data {
        Data([header] + remainingLength(body.count) + body)
    }

    /// Longueur restante : 7 bits par octet, bit fort = « il en reste ».
    static func remainingLength(_ length: Int) -> [UInt8] {
        var value = length
        var bytes: [UInt8] = []
        repeat {
            var byte = UInt8(value % 128)
            value /= 128
            if value > 0 { byte |= 0x80 }
            bytes.append(byte)
        } while value > 0
        return bytes
    }

    static func uint16(_ value: UInt16) -> [UInt8] { [UInt8(value >> 8), UInt8(value & 0xFF)] }

    static func string(_ text: String) -> [UInt8] {
        let utf8 = Array(text.utf8.prefix(Int(UInt16.max)))
        return uint16(UInt16(utf8.count)) + utf8
    }
}

/// Découpe le flux d'octets du broker en paquets. Les octets arrivent en morceaux quelconques :
/// un paquet peut être à cheval sur deux lectures, et une lecture peut en contenir plusieurs.
public struct MqttDecoder: Sendable {
    /// Au-delà, le flux est tenu pour corrompu ou hostile. Une mesure de sonde fait moins de 1 Kio.
    public static let defaultLimit = 256 * 1024
    private var buffer: [UInt8] = []
    private let limit: Int

    public init(limit: Int = MqttDecoder.defaultLimit) {
        self.limit = limit
    }

    /// Rend les paquets complets reçus jusqu'ici. Après une erreur, le flux n'est plus lisible :
    /// fermer la connexion.
    public mutating func feed(_ data: Data) throws -> [MqttPacket] {
        buffer += data
        var packets: [MqttPacket] = []
        while let (header, bodyStart, bodyLength) = try frame() {
            let body = Array(buffer[bodyStart..<(bodyStart + bodyLength)])
            buffer.removeFirst(bodyStart + bodyLength)
            packets.append(try Self.parse(header: header, body: body))
        }
        return packets
    }

    /// Premier paquet du tampon, s'il est complet : son premier octet, où commence son corps, sa longueur.
    private func frame() throws -> (UInt8, Int, Int)? {
        guard buffer.count >= 2 else { return nil }
        var length = 0
        var multiplier = 1
        var index = 1
        while true {
            guard index < buffer.count else { return nil }   // la longueur elle-même est incomplète
            let byte = buffer[index]
            length += Int(byte & 0x7F) * multiplier
            index += 1
            if byte & 0x80 == 0 { break }
            multiplier *= 128
            guard index <= 4 else { throw MqttError.malformed("longueur restante sur plus de 4 octets") }
        }
        guard length <= limit else { throw MqttError.tooLarge(length) }
        guard buffer.count >= index + length else { return nil }
        return (buffer[0], index, length)
    }

    static func parse(header: UInt8, body: [UInt8]) throws -> MqttPacket {
        let type = header >> 4
        switch type {
        case 2:
            guard body.count == 2 else { throw MqttError.malformed("CONNACK de \(body.count) octets") }
            return .connack(sessionPresent: body[0] & 0x01 != 0, returnCode: body[1])
        case 3:
            let qos = (header >> 1) & 0x03
            guard qos < 3 else { throw MqttError.malformed("PUBLISH en QoS 3") }
            guard body.count >= 2 else { throw MqttError.malformed("PUBLISH sans sujet") }
            let topicLength = Int(body[0]) << 8 | Int(body[1])
            var cursor = 2 + topicLength
            guard body.count >= cursor else { throw MqttError.malformed("sujet plus long que le paquet") }
            guard let topic = String(bytes: body[2..<cursor], encoding: .utf8) else {
                throw MqttError.malformed("sujet illisible en UTF-8")
            }
            var packetId: UInt16?
            if qos > 0 {
                guard body.count >= cursor + 2 else { throw MqttError.malformed("PUBLISH QoS \(qos) sans identifiant") }
                packetId = UInt16(body[cursor]) << 8 | UInt16(body[cursor + 1])
                cursor += 2
            }
            return .publish(topic: topic, payload: Data(body[cursor...]), qos: qos, retain: header & 0x01 != 0, packetId: packetId)
        case 9:
            guard body.count >= 3 else { throw MqttError.malformed("SUBACK de \(body.count) octets") }
            return .suback(packetId: UInt16(body[0]) << 8 | UInt16(body[1]), returnCodes: Array(body[2...]))
        case 13:
            return .pingresp
        default:
            return .other(type: type)
        }
    }
}
