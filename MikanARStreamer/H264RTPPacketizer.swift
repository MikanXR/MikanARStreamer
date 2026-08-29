import CoreMedia
import Foundation
import VideoToolbox
import simd

// MARK: - Wire protocol constants

/// RTP payload type for H.264 (dynamic, must match Mikan's decoder).
@usableFromInline let RTPPayloadTypeH264: UInt8 = 96

/// Maximum UDP payload size (MTU safety margin; leaves room for IP+UDP headers).
@usableFromInline let MaxUDPPayloadSize = 1200

/// Default SSRC — "MIK1" in ASCII. Mikan correlates by header extension, not SSRC.
@usableFromInline let DefaultSSRC: UInt32 = 0x4D494B31

/// The fixed RFC 5285 extension id both sides use for the pose-bearing RTP header
/// extension - must match `kARKitRTPHeaderExtensionId` in Mikan's
/// `ARKitRTPHeaderExtension.h`.
private let arkitRTPHeaderExtensionId: UInt8 = 1

// MARK: - RTPPose

/// Per-frame pose sample carried in the video RTP stream's header extension (see
/// `H264RTPPacketizer.makeExtensionPayload`). Bridged from `StreamingSession`'s
/// captured frame across the `VTCompressionSession` async encode boundary - only
/// `frameSeq` survives that boundary natively (smuggled via refcon - see
/// `H264Encoder`), so `StreamingSession` stashes the rest in a side table keyed
/// by `frameSeq` and hands it back here once the corresponding `EncodedFrame`
/// comes out the other side.
public struct RTPPose: Sendable {
    public let transform: simd_float4x4
    public let intrinsics: simd_float3x3
    public let imageResolution: CGSize

    public init(transform: simd_float4x4, intrinsics: simd_float3x3, imageResolution: CGSize) {
        self.transform = transform
        self.intrinsics = intrinsics
        self.imageResolution = imageResolution
    }
}

// MARK: - NAL unit

/// A single H.264 NAL unit extracted from AVCC format.
/// Internal so the test target (which compiles this source directly) can use it.
struct NALUnit {
    let data: Data
    let type: UInt8

    /// Whether this NAL unit is a keyframe-carrying slice (IDR, type 5).
    var isIDR: Bool { type == 5 }

    /// Whether this NAL unit is a non-fragmentation wrapper (types 0–23).
    var isSingleNAL: Bool { type <= 23 }
}

// MARK: - H264RTPPacketizer

/// Converts VTCompressionSession output (AVCC) into RFC 6184 RTP packets.
///
/// VTCompressionSession produces H.264 in **AVCC** format — a concatenation of
/// length-prefixed NAL units (`[4B big-endian length][NAL data]`).  RFC 6184
/// requires **Annex-B** style NAL units inside RTP packets, with either single-NAL-unit
/// mode (types 0–23) or FU-A fragmentation (types 28).
///
/// This packetizer:
/// 1. Extracts NAL units from the AVCC-length-prefixed byte stream.
/// 2. On keyframes, prepends SPS/PPS from the format description.
/// 3. Packetizes each NAL unit into one or more RTP packets:
///    - ≤ `maxPayloadSize` bytes → single-NAL-unit mode
///    - larger → FU-A fragments per RFC 6184 §5.8
/// 4. Attaches an RFC 5285 two-byte-header extension carrying `frameSeq` +
///    `captureTimestampUs` + the frame-coupled camera pose, on every packet.
///
/// Maintains a monotonically incrementing RTP sequence number across calls.
public final class H264RTPPacketizer {

    /// RTP sequence number (16-bit, wraps at UInt16.max per standard RTP behavior).
    private var _sequenceNumber: UInt16 = 0

    /// Memoizes the SPS rewrite, which sees the same bytes on every keyframe.
    /// Keyed on the input so a mid-stream format change (a resolution or frame
    /// rate switch reissues the SPS) re-parses instead of serving a stale answer.
    private var _cachedSPSInput: Data?
    private var _cachedSPSOutput: Data?

    /// Synchronization source identifier.
    private let ssrc: UInt32

    /// Maximum size of the complete UDP datagram (RTP header + extension + payload).
    private let maxPayloadSize: Int

    /// Fixed RTP header size in bytes (V/P/X/CC/M/PT + seq + timestamp + SSRC; CC=0).
    private let rtpHeaderSize = 12

    /// Fixed RFC 5285 two-byte-header extension size in bytes: 4-byte generic
    /// extension header (`0x1000` profile + length) + 2-byte per-element ID/length
    /// + 100-byte pose payload, padded to the next 4-byte boundary (+2 bytes).
    /// Always this fixed size regardless of whether a real pose was available for
    /// this frame (see `makeExtensionPayload`'s zero-fallback) - the extension's
    /// size (and therefore the FU-A fragmentation budget derived from it) must
    /// stay constant per packet, not vary with pose availability.
    private let extensionSize = 108

    // MARK: - Init

    public init(ssrc: UInt32 = DefaultSSRC, maxPayloadSize: Int = MaxUDPPayloadSize) {
        self.ssrc = ssrc
        self.maxPayloadSize = maxPayloadSize
    }

    // MARK: - Public API

    /// Packetize an encoded frame into an array of RTP UDP datagrams.
    ///
    /// - Parameters:
    ///   - frame: Encoded frame from ``H264Encoder``.
    ///   - pose: The frame-coupled camera pose for `frame.frameSeq`, if
    ///     `StreamingSession`'s pending-pose side table still had it by the time
    ///     this frame came back from the encoder (should be the common case -
    ///     see that type's own eviction note for the rare miss).  `nil` still
    ///     produces a full-size extension with a zeroed pose payload, not a
    ///     smaller one - see `makeExtensionPayload`.
    /// - Returns: Array of `Data`, each ready to send as one UDP datagram.
    ///   Packets for the same access unit share the same header extension values;
    ///   the last packet has the RTP marker bit set.
    public func packetize(_ frame: EncodedFrame, pose: RTPPose?) -> [Data] {
        let nalUnits = extractNALUnits(from: frame.sampleBuffer, isKeyFrame: frame.isKeyFrame)
        return packetizeRTP(
            nalUnits: nalUnits,
            frameSeq: frame.frameSeq,
            timestampUs: frame.captureTimestampUs,
            pose: pose
        )
    }

    // MARK: - AVCC → NAL unit extraction

    /// Extract individual NAL units from a CMSampleBuffer's AVCC data.
    ///
    /// AVCC format: concatenation of `[4B big-endian length][NAL bytes]`.
    /// On keyframes, SPS/PPS from the format description are prepended.
    ///
    /// - Parameters:
    ///   - sampleBuffer: Encoded sample buffer from VTCompressionSession.
    ///   - isKeyFrame: Whether this access unit is a keyframe (triggers SPS/PPS prepend).
    /// - Returns: Array of NAL units in packetization order.
    func extractNALUnits(from sampleBuffer: CMSampleBuffer, isKeyFrame: Bool) -> [NALUnit] {
        var nalUnits: [NALUnit] = []

        if isKeyFrame {
            nalUnits.append(contentsOf: extractParameterSets(from: sampleBuffer))
        }

        nalUnits.append(contentsOf: parseAVCC(from: sampleBuffer))
        return nalUnits
    }

    /// Extract SPS/PPS parameter sets from the format description.
    private func extractParameterSets(from sampleBuffer: CMSampleBuffer) -> [NALUnit] {
        guard let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer) else {
            return []
        }

        var count: size_t = 0
        CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            formatDescription,
            parameterSetIndex: 0,
            parameterSetPointerOut: nil,
            parameterSetSizeOut: nil,
            parameterSetCountOut: &count,
            nalUnitHeaderLengthOut: nil
        )

        var parameterSets: [NALUnit] = []
        for index in 0..<count {
            var ptr: UnsafePointer<UInt8>?
            var size: size_t = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                formatDescription,
                parameterSetIndex: index,
                parameterSetPointerOut: &ptr,
                parameterSetSizeOut: &size,
                parameterSetCountOut: nil,
                nalUnitHeaderLengthOut: nil
            )

            guard let p = ptr, size > 0 else { continue }
            let dataLength = Int(size)
            var data = Data(bytes: p, count: dataLength)
            guard let firstByte = data.first else { continue }
            let nalType = firstByte & 0x1F
            if nalType == 7 {
                data = rewrittenSPS(for: data)
            }
            parameterSets.append(NALUnit(data: data, type: nalType))
        }

        return parameterSets
    }

    /// Rewrite the SPS so decoders stop reserving a level-sized decoded picture
    /// buffer, memoized because the same SPS arrives on every keyframe and the
    /// parse is pure. Same threading story as `_sequenceNumber`: the encoder
    /// callback is the only caller.
    ///
    /// A stream we cannot parse is passed through untouched rather than dropped,
    /// so the worst case is the buffering behaviour we had before.
    private func rewrittenSPS(for original: Data) -> Data {
        if original == _cachedSPSInput, let rewritten = _cachedSPSOutput {
            return rewritten
        }

        let rewritten = H264SPSRewriter.withoutFrameReordering(original)
        if rewritten == nil {
            DebugLog.warning(
                "Packetizer",
                "SPS rewrite failed, sending original (decoder will buffer to level depth)"
            )
        }
        _cachedSPSInput = original
        _cachedSPSOutput = rewritten ?? original
        return _cachedSPSOutput ?? original
    }

    /// Parse AVCC-length-prefixed NAL units from a sample buffer's block buffer.
    private func parseAVCC(from sampleBuffer: CMSampleBuffer) -> [NALUnit] {
        guard let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
            return []
        }

        var length: Int = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(
            dataBuffer,
            atOffset: 0,
            lengthAtOffsetOut: &length,
            totalLengthOut: nil,
            dataPointerOut: &dataPointer
        ) == noErr,
              let rawPtr = dataPointer,
              length > 0 else {
            return []
        }

        // Read from the block buffer as a UInt8 array via raw pointer reinterpret.
        let raw = UnsafeRawPointer(rawPtr)
        let bytes: [UInt8] = (0..<length).map { raw.load(fromByteOffset: $0, as: UInt8.self) }
        var offset: Int = 0
        var nalUnits: [NALUnit] = []

        while offset + 4 <= length {
            let b0 = UInt32(bytes[offset])
            let b1 = UInt32(bytes[offset + 1])
            let b2 = UInt32(bytes[offset + 2])
            let b3 = UInt32(bytes[offset + 3])
            let nalLength = (b0 << 24) | (b1 << 16) | (b2 << 8) | b3

            let nalSize = Int(nalLength)
            guard offset + 4 + nalSize <= length, nalSize > 0 else {
                break
            }

            let dataStart = offset + 4
            let nalBytes = bytes[dataStart..<dataStart + nalSize]
            let nalData = Data(nalBytes)
            guard let firstByte = nalData.first else {
                offset += 4 + nalSize
                continue
            }
            let nalType = firstByte & 0x1F
            nalUnits.append(NALUnit(data: nalData, type: nalType))
            offset += 4 + nalSize
        }

        return nalUnits
    }

    // MARK: - RTP packetization (RFC 6184)

    /// Packetize an array of NAL units into RTP datagrams.
    func packetizeRTP(nalUnits: [NALUnit], frameSeq: UInt32, timestampUs: UInt64, pose: RTPPose?) -> [Data] {
        var packets: [Data] = []

        for (index, nal) in nalUnits.enumerated() {
            let isLast = (index == nalUnits.count - 1)
            let rtpPackets = makeRTPPackets(
                nal: nal,
                marker: isLast,
                frameSeq: frameSeq,
                timestampUs: timestampUs,
                pose: pose
            )
            packets.append(contentsOf: rtpPackets)
        }

        return packets
    }

    /// Convert one NAL unit into one or more RTP packets.
    private func makeRTPPackets(
        nal: NALUnit,
        marker: Bool,
        frameSeq: UInt32,
        timestampUs: UInt64,
        pose: RTPPose?
    ) -> [Data] {
        // Fragment when the complete datagram (RTP header + extension + NAL data)
        // would exceed the UDP payload budget.
        if rtpHeaderSize + extensionSize + nal.data.count <= maxPayloadSize {
            return [makeSingleNALPacket(
                nalData: nal.data,
                marker: marker,
                frameSeq: frameSeq,
                timestampUs: timestampUs,
                pose: pose
            )]
        } else {
            return makeFUAPackets(
                nal: nal,
                marker: marker,
                frameSeq: frameSeq,
                timestampUs: timestampUs,
                pose: pose
            )
        }
    }

    /// Build a single-NAL-unit-mode RTP packet (RFC 6184 §5.1).
    private func makeSingleNALPacket(
        nalData: Data,
        marker: Bool,
        frameSeq: UInt32,
        timestampUs: UInt64,
        pose: RTPPose?
    ) -> Data {
        var packet = Data()
        packet.append(contentsOf: makeRTPHeader(marker: marker, timestampUs: timestampUs))
        packet.append(contentsOf: makeExtensionPayload(frameSeq: frameSeq, timestampUs: timestampUs, pose: pose))
        packet.append(contentsOf: nalData)
        return packet
    }

    /// Build FU-A fragmented RTP packets (RFC 6184 §5.8).
    private func makeFUAPackets(
        nal: NALUnit,
        marker: Bool,
        frameSeq: UInt32,
        timestampUs: UInt64,
        pose: RTPPose?
    ) -> [Data] {
        let payload = stripNALHeader(nal.data)
        // Preserve the original NAL header's F/NRI bits for the FU indicator (the
        // low 5 type bits in `nal.type` don't carry them).
        let nalHeaderByte = nal.data.first ?? 0
        // Fragment data budget = UDP payload budget minus the RTP header, the
        // extension, and the two FU bytes (indicator + header).
        let fragSize = max(1, maxPayloadSize - rtpHeaderSize - extensionSize - 2)
        var packets: [Data] = []
        var offset: Int = 0

        while offset < payload.count {
            let fragEnd = min(offset + fragSize, payload.count)
            let isFirst = (offset == 0)
            let isLast = (fragEnd == payload.count)

            var packet = Data()
            packet.append(contentsOf: makeRTPHeader(marker: isLast && marker, timestampUs: timestampUs))
            packet.append(contentsOf: makeExtensionPayload(frameSeq: frameSeq, timestampUs: timestampUs, pose: pose))
            packet.append(makeFUIndicator(nalHeaderByte))
            packet.append(makeFUHeader(start: isFirst, end: isLast, nalType: nal.type))
            packet.append(payload[offset..<fragEnd])

            packets.append(packet)
            offset = fragEnd
        }

        return packets
    }

    /// Strip the NAL unit header byte to get the raw payload for FU-A fragmentation.
    private func stripNALHeader(_ nalData: Data) -> Data {
        guard !nalData.isEmpty else { return nalData }
        return Data(nalData.dropFirst())
    }

    // MARK: - RTP header construction

    /// Build the 12-byte standard RTP header + 4-byte RFC 5285 extension header.
    private func makeRTPHeader(marker: Bool, timestampUs: UInt64) -> [UInt8] {
        var header = [UInt8](repeating: 0, count: 12)

        // Byte 0: V=2, P=0, X=1 (extension), CC=0.
        header[0] = 0x90

        // Byte 1: PT=96, marker bit.
        header[1] = RTPPayloadTypeH264 | (marker ? 0x80 : 0)

        // Bytes 2-3: sequence number (big-endian, auto-increment).
        let seqBytes = withUnsafeBytes(of: _sequenceNumber.bigEndian) { Array($0) }
        header[2] = seqBytes[0]
        header[3] = seqBytes[1]
        _sequenceNumber &+= 1

        // Bytes 4-7: RTP timestamp (90kHz clock rate, standard for H.264).
        // The RTP timestamp is a 32-bit 90kHz counter that is defined to wrap, so
        // use a wrapping multiply + truncating conversion. A plain `timestampUs * 90`
        // overflows UInt64 (and then UInt32) for large capture timestamps.
        let rtpTs = UInt32(truncatingIfNeeded: timestampUs &* 90)
        let tsBytes = withUnsafeBytes(of: rtpTs.bigEndian) { Array($0) }
        header[4] = tsBytes[0]
        header[5] = tsBytes[1]
        header[6] = tsBytes[2]
        header[7] = tsBytes[3]

        // Bytes 8-11: SSRC (big-endian).
        let ssrcBytes = withUnsafeBytes(of: ssrc.bigEndian) { Array($0) }
        header[8] = ssrcBytes[0]
        header[9] = ssrcBytes[1]
        header[10] = ssrcBytes[2]
        header[11] = ssrcBytes[3]

        return header
    }

    /// Build the RFC 5285 §4.3 two-byte-header extension block (108 bytes total),
    /// carrying `frameSeq` + `captureTimestampUs` + the frame-coupled pose on
    /// every packet (unlike the earlier frameSeq-only extension, which used the
    /// smaller one-byte-header form - see `ARKitRTPHeaderExtension.h` on the
    /// Mikan side for the tolerant reader that accepts either).
    ///
    /// Layout:
    ///  - Bytes 0-1: `0x10 0x00` — the two-byte-header form's fixed "defined by
    ///    profile" value (RFC 5285 §4.3; appbits=0). NOT the same magic as the
    ///    one-byte form's `0xBEDE` cookie - a receiver that only recognizes
    ///    `0xBEDE` will not misparse this as a malformed one-byte block, since
    ///    the two are numerically distinct.
    ///  - Bytes 2-3: length, in 32-bit words, of everything that follows (`0x00
    ///    0x1A` = 26 words = 104 bytes: the 2-byte element header + 100-byte
    ///    pose payload + 2 bytes of zero padding to reach the 4-byte boundary).
    ///  - Byte 4: element ID (`arkitRTPHeaderExtensionId` = 1, matches
    ///    `kARKitRTPHeaderExtensionId` in Mikan's `ARKitRTPHeaderExtension.h`).
    ///  - Byte 5: element length in bytes = 100 (unlike the one-byte form, the
    ///    two-byte form's length byte is the literal byte count, not length-1).
    ///  - Bytes 6-105: the 100-byte pose-bearing payload, big-endian - byte-exact
    ///    mirror of `ARKitPoseInRTPPayload` in Mikan's `ARKitWireProtocol.h`:
    ///    `frameSeq(4) | captureTimestampUs(8) | transform[16](64) |
    ///    fx,fy,cx,cy(16) | imageWidth,imageHeight(8)`.
    ///  - Bytes 106-107: zero padding.
    private func makeExtensionPayload(frameSeq: UInt32, timestampUs: UInt64, pose: RTPPose?) -> [UInt8] {
        var payload = [UInt8]()
        payload.append(0x10)
        payload.append(0x00)
        payload.append(0x00)
        payload.append(0x1A) // 26 words = 104 bytes

        payload.append(arkitRTPHeaderExtensionId)
        payload.append(100)

        appendBE(&payload, frameSeq)
        appendBE(&payload, timestampUs)

        if let pose {
            // Row-major on the wire; simd_float4x4 is column-major in memory - see
            // elementRowCol()'s comment (relocated verbatim from
            // PosePacketFramer.swift, the trusted/already-unit-tested transpose
            // logic - not reimplemented, to avoid reintroducing the exact
            // row/column-major bug this whole redesign is meant to avoid).
            for row in 0..<4 {
                for col in 0..<4 {
                    appendBE(&payload, elementRowCol(row, col, pose.transform))
                }
            }
            // intrinsics matrix layout:  [fx  0  cx]
            //                            [0   fy cy]
            //                            [0   0  1 ]
            // Column-major storage: columns.0=(fx,0,0), columns.1=(0,fy,0), columns.2=(cx,cy,1)
            appendBE(&payload, pose.intrinsics.columns.0.x) // fx
            appendBE(&payload, pose.intrinsics.columns.1.y) // fy
            appendBE(&payload, pose.intrinsics.columns.2.x) // cx
            appendBE(&payload, pose.intrinsics.columns.2.y) // cy
            appendBE(&payload, Float32(pose.imageResolution.width))
            appendBE(&payload, Float32(pose.imageResolution.height))
        } else {
            // No pose was found for this frameSeq in StreamingSession's pending-pose
            // side table (should be rare - see that type's eviction note). Emit a
            // well-formed but zeroed pose rather than shrinking the extension, since
            // the extension's size must stay constant per packet regardless of pose
            // availability (see `extensionSize`'s own comment).
            payload.append(contentsOf: [UInt8](repeating: 0, count: 22 * 4))
        }

        payload.append(contentsOf: [0x00, 0x00])

        return payload
    }

    // MARK: - Pose payload big-endian helpers (relocated verbatim from
    // PosePacketFramer.swift - see that file's own comment on why the transpose
    // must not be reimplemented from scratch)

    /// Access element at mathematical position [row, col] from simd_float4x4.
    ///
    /// simd_float4x4's subscript `m[a, b]` returns `columns[a][b]` — i.e. the
    /// element at **row b, column a**.  To get the mathematical element at [row, col]
    /// we must call `m[col, row]`.
    private func elementRowCol(_ row: Int, _ col: Int, _ m: simd_float4x4) -> Float32 {
        return m[col, row]
    }

    /// Append a UInt32 in big-endian byte order.
    private func appendBE(_ buffer: inout [UInt8], _ value: UInt32) {
        buffer.append(contentsOf: withUnsafeBytes(of: value.bigEndian) { Array($0) })
    }

    /// Append a UInt64 in big-endian byte order.
    private func appendBE(_ buffer: inout [UInt8], _ value: UInt64) {
        buffer.append(contentsOf: withUnsafeBytes(of: value.bigEndian) { Array($0) })
    }

    /// Append a Float32 in big-endian byte order.
    /// Floats have no native endianness — we re-interpret the bit pattern as a UInt32,
    /// swap to big-endian, then extract bytes via withUnsafeBytes (same approach
    /// PosePacketFramer.swift's own writeBE(Float32) uses).
    private func appendBE(_ buffer: inout [UInt8], _ value: Float32) {
        buffer.append(contentsOf: withUnsafeBytes(of: value.bitPattern.bigEndian) { Array($0) })
    }

    // MARK: - FU-A helpers

    /// Build the FU indicator byte: F/NRI from the original NAL header byte, type=28 (FU-A).
    private func makeFUIndicator(_ nalHeaderByte: UInt8) -> UInt8 {
        return (nalHeaderByte & 0xE0) | 0x1C
    }

    /// Build the FU header byte: S/R/E bits + original NAL type.
    private func makeFUHeader(start: Bool, end: Bool, nalType: UInt8) -> UInt8 {
        var h: UInt8 = 0
        if start { h |= 0x80 }
        if end { h |= 0x40 }
        h |= (nalType & 0x1F)
        return h
    }
}
