// SPDX-License-Identifier: AGPL-3.0-or-later
// MQTT 3.1.1, part abonné (F8 lot 3) : octets fabriqués et octets lus, sans réseau.

import Foundation
import Testing
@testable import AdeonaCore

private func publish(topic: String, payload: [UInt8], header: UInt8 = 0x31, packetId: UInt16? = nil) -> Data {
    var body = MqttEncoder.string(topic)
    if let packetId { body += MqttEncoder.uint16(packetId) }
    body += payload
    return MqttEncoder.packet(header: header, body: body)
}

// MARK: - Ce que le Mac envoie

@Test func connectIsACleanSessionWithoutCredentials() {
    let bytes = [UInt8](MqttEncoder.connect(clientId: "nh", keepAlive: 60))
    #expect(bytes == [0x10, 14, 0, 4, 0x4D, 0x51, 0x54, 0x54, 4, 0x02, 0, 60, 0, 2, 0x6E, 0x68])
}

@Test func subscribeCarriesItsIdAndEachTopic() {
    let bytes = [UInt8](MqttEncoder.subscribe(packetId: 7, topics: ["a/#", "b"]))
    #expect(bytes == [0x82, 12, 0, 7, 0, 3, 0x61, 0x2F, 0x23, 0, 0, 1, 0x62, 0])
}

@Test func smallPacketsAreExact() {
    #expect([UInt8](MqttEncoder.puback(packetId: 0x1234)) == [0x40, 2, 0x12, 0x34])
    #expect([UInt8](MqttEncoder.pingreq) == [0xC0, 0])
    #expect([UInt8](MqttEncoder.disconnect) == [0xE0, 0])
}

@Test func remainingLengthUsesSevenBitsPerByte() {
    #expect(MqttEncoder.remainingLength(0) == [0])
    #expect(MqttEncoder.remainingLength(127) == [127])
    #expect(MqttEncoder.remainingLength(128) == [0x80, 1])
    #expect(MqttEncoder.remainingLength(16_383) == [0xFF, 0x7F])
    #expect(MqttEncoder.remainingLength(16_384) == [0x80, 0x80, 1])
}

// MARK: - Ce que le broker renvoie

@Test func connackSubackAndPingrespAreRead() throws {
    var decoder = MqttDecoder()
    let packets = try decoder.feed(Data([0x20, 2, 0, 0, 0x90, 3, 0, 7, 0, 0xD0, 0]))
    #expect(packets == [.connack(sessionPresent: false, returnCode: 0), .suback(packetId: 7, returnCodes: [0]), .pingresp])
}

@Test func aRefusedConnectionKeepsItsCode() throws {
    var decoder = MqttDecoder()
    let read1 = try decoder.feed(Data([0x20, 2, 0, 5]))
    #expect(read1 == [.connack(sessionPresent: false, returnCode: 5)])
}

@Test func aRetainedPublishIsRead() throws {
    var decoder = MqttDecoder()
    let packets = try decoder.feed(publish(topic: "probes/vps/health", payload: [0x7B, 0x7D]))
    #expect(packets == [.publish(topic: "probes/vps/health", payload: Data([0x7B, 0x7D]), qos: 0, retain: true, packetId: nil)])
}

@Test func aQosOnePublishCarriesTheIdToAcknowledge() throws {
    var decoder = MqttDecoder()
    let packets = try decoder.feed(publish(topic: "t", payload: [1], header: 0x32, packetId: 513))
    #expect(packets == [.publish(topic: "t", payload: Data([1]), qos: 1, retain: false, packetId: 513)])
}

@Test func aPacketSplitAcrossReadsWaitsForItsEnd() throws {
    var decoder = MqttDecoder()
    let whole = [UInt8](publish(topic: "a/b", payload: Array(repeating: 9, count: 300)))
    #expect(whole[1] & 0x80 != 0)   // longueur restante sur deux octets
    let read2 = try decoder.feed(Data(whole[0..<1]))
    #expect(read2.isEmpty)
    let read3 = try decoder.feed(Data(whole[1..<2]))
    #expect(read3.isEmpty)
    let read4 = try decoder.feed(Data(whole[2..<150]))
    #expect(read4.isEmpty)
    let packets = try decoder.feed(Data(whole[150...]) + Data([0xD0, 0]))
    #expect(packets.count == 2)
    guard case .publish(let topic, let payload, _, _, _) = packets[0] else {
        Issue.record("premier paquet inattendu")
        return
    }
    #expect(topic == "a/b")
    #expect(payload.count == 300)
    #expect(packets[1] == .pingresp)
}

@Test func anUnknownPacketIsSkippedNotFatal() throws {
    var decoder = MqttDecoder()
    let read5 = try decoder.feed(Data([0xB0, 2, 0, 1, 0xD0, 0]))
    #expect(read5 == [.other(type: 11), .pingresp])
}

@Test func aLengthOnFiveBytesIsMalformed() {
    var decoder = MqttDecoder()
    #expect(throws: MqttError.self) { try decoder.feed(Data([0x30, 0x80, 0x80, 0x80, 0x80, 1])) }
}

@Test func anOversizedPacketIsRefusedBeforeBeingBuffered() {
    var decoder = MqttDecoder(limit: 1000)
    #expect(throws: MqttError.tooLarge(2000)) { try decoder.feed(Data([0x30] + MqttEncoder.remainingLength(2000))) }
}

@Test func aTopicLongerThanThePacketIsMalformed() {
    var decoder = MqttDecoder()
    #expect(throws: MqttError.self) { try decoder.feed(Data([0x30, 3, 0, 9, 0x61])) }
}
