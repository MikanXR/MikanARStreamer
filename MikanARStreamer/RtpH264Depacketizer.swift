import Foundation

/// The fields of one RTP packet this app reads. Pure parsing, so it is tested on bytes.
struct RtpPacket: Equatable {
    let sequence: UInt16
    let timestamp: UInt32
    let marker: Bool
    let payloadType: UInt8
    let payload: Data

    /// Parses the fixed header, skips the CSRC list and a header extension when the X bit
    /// is set, and drops padding when the P bit is set. Nil for anything shorter than a
    /// header or not RTP version 2.
    static func parse(_ data: Data) -> RtpPacket? {
        let bytes = [UInt8](data)
        guard bytes.count >= 12, bytes[0] >> 6 == 2 else { return nil }
        let hasPadding = bytes[0] & 0x20 != 0
        let hasExtension = bytes[0] & 0x10 != 0
        let csrcCount = Int(bytes[0] & 0x0F)
        var offset = 12 + csrcCount * 4
        guard bytes.count >= offset else { return nil }
        if hasExtension {
            guard bytes.count >= offset + 4 else { return nil }
            let extensionWords = Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])
            offset += 4 + extensionWords * 4
            guard bytes.count >= offset else { return nil }
        }
        var end = bytes.count
        if hasPadding {
            let padding = Int(bytes[end - 1])
            guard padding > 0, end - padding >= offset else { return nil }
            end -= padding
        }
        return RtpPacket(
            sequence: UInt16(bytes[2]) << 8 | UInt16(bytes[3]),
            timestamp: UInt32(bytes[4]) << 24 | UInt32(bytes[5]) << 16 | UInt32(bytes[6]) << 8 | UInt32(bytes[7]),
            marker: bytes[1] & 0x80 != 0,
            payloadType: bytes[1] & 0x7F,
            payload: data.subdata(in: offset..<end))
    }
}

/// The NAL units of one picture, in the order they arrived, with the RTP timestamp they share.
struct H264AccessUnit: Equatable {
    let nalUnits: [Data]
    let rtpTimestamp: UInt32

    var containsIDR: Bool { nalUnits.contains { ($0.first ?? 0) & 0x1F == 5 } }
}

/// Turns RTP packets back into H.264 access units (RFC 6184): single NAL units, FU-A
/// fragments reassembled, STAP-A aggregates split. The RTP marker bit closes an access
/// unit, and a timestamp change closes one whose marker packet was lost. A gap in the
/// sequence numbers drops everything until the next access unit that carries an IDR,
/// since a picture decoded against lost references is worse than a held frame.
/// Pure logic: the receiver feeds datagrams in and takes access units out.
struct RtpH264Depacketizer {
    private(set) var packetsReceived: UInt64 = 0
    private(set) var packetsLost: UInt64 = 0
    private(set) var accessUnitsEmitted: UInt64 = 0
    private(set) var accessUnitsDropped: UInt64 = 0

    private var expectedSequence: UInt16?
    private var pendingNALs: [Data] = []
    private var pendingTimestamp: UInt32?
    private var fragment: Data?
    private var waitingForIDR = false

    /// Feeds one datagram and returns the access unit it completed, if any.
    mutating func feed(_ datagram: Data) -> H264AccessUnit? {
        guard let packet = RtpPacket.parse(datagram) else { return nil }
        packetsReceived += 1

        if let expected = expectedSequence, packet.sequence != expected {
            // A gap: count what went missing, drop the half-built picture, and hold out
            // for a keyframe. A reordered late packet counts as a gap too.
            packetsLost += UInt64(packet.sequence &- expected)
            discardPending()
            waitingForIDR = true
        }
        expectedSequence = packet.sequence &+ 1

        var completed: H264AccessUnit?
        if let pendingTimestamp, pendingTimestamp != packet.timestamp, !pendingNALs.isEmpty {
            // The previous picture's marker packet never came
            completed = closePending()
        }
        pendingTimestamp = packet.timestamp

        appendPayload(packet.payload)

        if packet.marker, !pendingNALs.isEmpty {
            // A marker closes this picture; a picture closed by the timestamp rule above
            // is returned first and this one waits for the next feed, which is rare
            let closed = closePending()
            if completed == nil {
                completed = closed
            } else if let closed {
                pendingNALs = closed.nalUnits
                pendingTimestamp = closed.rtpTimestamp
            }
        }
        return completed
    }

    private mutating func appendPayload(_ payload: Data) {
        guard let first = payload.first else { return }
        let nalType = first & 0x1F
        switch nalType {
        case 1...23:
            fragment = nil
            pendingNALs.append(payload)
        case 24:
            // STAP-A: a list of 16-bit lengths each followed by a NAL unit
            fragment = nil
            var offset = 1
            while offset + 2 <= payload.count {
                let length = Int(payload[payload.startIndex + offset]) << 8 | Int(payload[payload.startIndex + offset + 1])
                offset += 2
                guard length > 0, offset + length <= payload.count else { break }
                pendingNALs.append(payload.subdata(in: (payload.startIndex + offset)..<(payload.startIndex + offset + length)))
                offset += length
            }
        case 28:
            // FU-A: the indicator keeps F and NRI, the header carries start, end and the type
            guard payload.count >= 2 else { return }
            let indicator = payload[payload.startIndex]
            let header = payload[payload.startIndex + 1]
            let isStart = header & 0x80 != 0
            let isEnd = header & 0x40 != 0
            let body = payload.subdata(in: (payload.startIndex + 2)..<payload.endIndex)
            if isStart {
                var unit = Data([(indicator & 0xE0) | (header & 0x1F)])
                unit.append(body)
                fragment = unit
            } else if fragment != nil {
                fragment?.append(body)
            } else {
                // A middle or end fragment with no start: the start was lost
                return
            }
            if isEnd, let unit = fragment {
                pendingNALs.append(unit)
                fragment = nil
            }
        default:
            // STAP-B, MTAP and FU-B are not produced by the editor's payloader
            fragment = nil
        }
    }

    private mutating func closePending() -> H264AccessUnit? {
        defer {
            pendingNALs.removeAll()
            fragment = nil
        }
        guard let timestamp = pendingTimestamp, !pendingNALs.isEmpty else { return nil }
        let unit = H264AccessUnit(nalUnits: pendingNALs, rtpTimestamp: timestamp)
        if waitingForIDR {
            guard unit.containsIDR else {
                accessUnitsDropped += 1
                return nil
            }
            waitingForIDR = false
        }
        accessUnitsEmitted += 1
        return unit
    }

    private mutating func discardPending() {
        if !pendingNALs.isEmpty || fragment != nil {
            accessUnitsDropped += 1
        }
        pendingNALs.removeAll()
        fragment = nil
        pendingTimestamp = nil
    }
}
