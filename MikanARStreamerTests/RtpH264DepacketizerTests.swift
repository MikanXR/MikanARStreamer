import XCTest

final class RtpH264DepacketizerTests: XCTestCase {

    // Well-formed parameter sets, the same ones the packetizer tests use
    private let sps = Data([0x27, 0x4D, 0x40, 0x0D, 0xA9, 0x18, 0x28, 0x3F, 0x60, 0x2D, 0x40, 0x80, 0x80, 0x8C, 0x2B, 0x5E, 0xF7, 0xC0, 0x40])
    private let pps = Data([0x28, 0xFE, 0x09, 0x88])

    private func slice(type: UInt8, length: Int, fill: UInt8) -> Data {
        var data = Data([UInt8(type | 0x60)])
        data.append(Data(repeating: fill, count: length - 1))
        return data
    }

    /// A packet the way the editor's payloader sends it: no extension, payload type 96
    private func packet(sequence: UInt16, timestamp: UInt32, marker: Bool, payload: Data) -> Data {
        var data = Data([UInt8(0x80), UInt8(96) | (marker ? UInt8(0x80) : UInt8(0))])
        data.append(contentsOf: [UInt8(sequence >> 8), UInt8(sequence & 0xFF)])
        data.append(contentsOf: [UInt8(timestamp >> 24), UInt8((timestamp >> 16) & 0xFF), UInt8((timestamp >> 8) & 0xFF), UInt8(timestamp & 0xFF)])
        data.append(contentsOf: [0x4D, 0x49, 0x4B, 0x31])
        data.append(payload)
        return data
    }

    private func stapA(_ units: [Data]) -> Data {
        var payload = Data([UInt8(24 | 0x60)])
        for unit in units {
            payload.append(contentsOf: [UInt8(unit.count >> 8), UInt8(unit.count & 0xFF)])
            payload.append(unit)
        }
        return payload
    }

    func testHeaderParsingSkipsExtensionAndPadding() throws {
        // X bit with a one-word extension, P bit with two padding bytes
        var data = Data([0xB0, 0xE0, 0x00, 0x07, 0, 0, 0x10, 0x00, 1, 2, 3, 4])
        data.append(contentsOf: [0xBE, 0xDE, 0x00, 0x01, 0xAA, 0xBB, 0xCC, 0xDD])
        data.append(contentsOf: [0x65, 0x01, 0x02])
        data.append(contentsOf: [0x00, 0x02])
        let packet = try XCTUnwrap(RtpPacket.parse(data))
        XCTAssertEqual(packet.sequence, 7)
        XCTAssertEqual(packet.timestamp, 0x1000)
        XCTAssertTrue(packet.marker)
        XCTAssertEqual(packet.payloadType, 96)
        XCTAssertEqual(packet.payload, Data([0x65, 0x01, 0x02]))
        XCTAssertNil(RtpPacket.parse(Data([0x80, 96])))
        XCTAssertNil(RtpPacket.parse(Data(repeating: 0, count: 12)))
    }

    func testRoundTripThroughTheAppsOwnPacketizer() {
        // The packetizer fragments a large slice into FU-A packets and sends the small ones whole
        let packetizer = H264RTPPacketizer(maxPayloadSize: 300)
        let idr = slice(type: 5, length: 1000, fill: 0x5A)
        let units = [NALUnit(data: sps, type: 7), NALUnit(data: pps, type: 8), NALUnit(data: idr, type: 5)]
        let packets = packetizer.packetizeRTP(nalUnits: units, frameSeq: 1, timestampUs: 1_000_000, pose: nil)
        XCTAssertGreaterThan(packets.count, 3)

        var depacketizer = RtpH264Depacketizer()
        var emitted: [H264AccessUnit] = []
        for datagram in packets {
            if let unit = depacketizer.feed(datagram) { emitted.append(unit) }
        }
        XCTAssertEqual(emitted.count, 1)
        XCTAssertEqual(emitted.first?.nalUnits, [sps, pps, idr])
        XCTAssertEqual(depacketizer.packetsReceived, UInt64(packets.count))
        XCTAssertEqual(depacketizer.packetsLost, 0)
        XCTAssertTrue(emitted.first?.containsIDR ?? false)
    }

    func testStapAAggregateSplitsIntoParameterSets() {
        var depacketizer = RtpH264Depacketizer()
        let picture = slice(type: 5, length: 40, fill: 0x11)
        XCTAssertNil(depacketizer.feed(packet(sequence: 10, timestamp: 900, marker: false, payload: stapA([sps, pps]))))
        let unit = depacketizer.feed(packet(sequence: 11, timestamp: 900, marker: true, payload: picture))
        XCTAssertEqual(unit?.nalUnits, [sps, pps, picture])
        XCTAssertEqual(unit?.rtpTimestamp, 900)
    }

    func testTimestampChangeClosesAPictureWithoutAMarker() {
        var depacketizer = RtpH264Depacketizer()
        let first = slice(type: 5, length: 20, fill: 0x01)
        let second = slice(type: 1, length: 20, fill: 0x02)
        XCTAssertNil(depacketizer.feed(packet(sequence: 1, timestamp: 100, marker: false, payload: first)))
        let closed = depacketizer.feed(packet(sequence: 2, timestamp: 200, marker: true, payload: second))
        XCTAssertEqual(closed?.nalUnits, [first])
        // The second picture is returned on the next feed
        let next = depacketizer.feed(packet(sequence: 3, timestamp: 300, marker: true, payload: slice(type: 1, length: 8, fill: 0x03)))
        XCTAssertEqual(next?.nalUnits, [second])
    }

    func testLossWaitsForTheNextKeyframe() {
        var depacketizer = RtpH264Depacketizer()
        let idr = slice(type: 5, length: 20, fill: 0x05)
        let p1 = slice(type: 1, length: 20, fill: 0x01)
        let p2 = slice(type: 1, length: 20, fill: 0x02)
        XCTAssertNotNil(depacketizer.feed(packet(sequence: 1, timestamp: 100, marker: true, payload: idr)))
        // Sequence 2 never arrives
        XCTAssertNil(depacketizer.feed(packet(sequence: 3, timestamp: 300, marker: true, payload: p1)))
        XCTAssertNil(depacketizer.feed(packet(sequence: 4, timestamp: 400, marker: true, payload: p2)))
        XCTAssertEqual(depacketizer.packetsLost, 1)
        XCTAssertEqual(depacketizer.accessUnitsDropped, 2)
        let recovered = depacketizer.feed(packet(sequence: 5, timestamp: 500, marker: true, payload: idr))
        XCTAssertEqual(recovered?.nalUnits, [idr])
        XCTAssertEqual(depacketizer.accessUnitsEmitted, 2)
    }

    func testFragmentWithoutItsStartIsIgnored() {
        var depacketizer = RtpH264Depacketizer()
        let endFragment = Data([UInt8(28 | 0x60), UInt8(0x40 | 5), 0xAA, 0xBB])
        XCTAssertNil(depacketizer.feed(packet(sequence: 1, timestamp: 100, marker: true, payload: endFragment)))
        XCTAssertEqual(depacketizer.accessUnitsEmitted, 0)
    }
}
