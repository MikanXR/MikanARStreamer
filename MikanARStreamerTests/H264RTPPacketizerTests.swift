import XCTest
import CoreMedia
import VideoToolbox
import simd

final class H264RTPPacketizerTests: XCTestCase {

    // Valid H.264 parameter sets produced by VideoToolbox (Main profile, 320x240).
    // These must be well-formed: CMVideoFormatDescriptionCreateFromH264ParameterSets
    // parses the SPS and rejects invalid bytes with kCMFormatDescriptionError_InvalidParameter.
    private static let testSPS: [UInt8] = [
        0x27, 0x4D, 0x40, 0x0D, 0xA9, 0x18, 0x28, 0x3F, 0x60, 0x2D,
        0x40, 0x80, 0x80, 0x8C, 0x2B, 0x5E, 0xF7, 0xC0, 0x40
    ]

    private static let testPPS: [UInt8] = [
        0x28, 0xFE, 0x09, 0x88
    ]

    // Fixed extension overhead this test file needs to reason about (mirrors
    // H264RTPPacketizer's own private `rtpHeaderSize`/`extensionSize` - those are
    // file-private to the packetizer's own file, so duplicated here; keep in sync
    // if either changes). Extension layout: RTP header(12) + generic ext header
    // profile+length(4) + element ID+length(2) + 100-byte pose payload + 2 bytes
    // padding = 12 + 108 = 120 bytes before NAL data begins.
    private static let rtpHeaderSize = 12
    private static let extensionSize = 108
    private static let payloadStartOffset = rtpHeaderSize + extensionSize

    private static func avccLengthPrefix(for nalData: [UInt8]) -> [UInt8] {
        let length = UInt32(nalData.count).bigEndian
        return Array(withUnsafeBytes(of: length) { Array($0) }) + nalData
    }

    // MARK: - Helpers

    private func createH264FormatDescription(sps: [UInt8]? = nil, pps: [UInt8]? = nil) -> CMFormatDescription? {
        let parameterSets = [sps, pps].compactMap { $0 }

        if parameterSets.isEmpty {
            var fd: CMFormatDescription?
            CMVideoFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                codecType: kCMVideoCodecType_H264,
                width: 0,
                height: 0,
                extensions: nil,
                formatDescriptionOut: &fd
            )
            return fd
        }

        // Build the pointer list inside nested `withUnsafeBufferPointer` closures so
        // every parameter-set buffer stays alive for the duration of the CM call.
        // (The previous version captured pointers into `Data` values that were freed
        // before the call, producing a nil format description.)
        return Self.withParameterSetPointers(parameterSets) { pointers, sizes in
            var fd: CMFormatDescription?
            CMVideoFormatDescriptionCreateFromH264ParameterSets(
                allocator: kCFAllocatorDefault,
                parameterSetCount: parameterSets.count,
                parameterSetPointers: pointers,
                parameterSetSizes: sizes,
                nalUnitHeaderLength: 4,
                formatDescriptionOut: &fd
            )
            return fd
        }
    }

    /// Invoke `body` with valid pointers/sizes for `sets`, keeping every buffer alive
    /// via nested `withUnsafeBufferPointer` scopes.
    private static func withParameterSetPointers<R>(
        _ sets: [[UInt8]],
        _ pointers: [UnsafePointer<UInt8>] = [],
        _ sizes: [Int] = [],
        _ body: ([UnsafePointer<UInt8>], [Int]) -> R
    ) -> R {
        guard let first = sets.first else {
            return body(pointers, sizes)
        }
        return first.withUnsafeBufferPointer { buffer in
            withParameterSetPointers(
                Array(sets.dropFirst()),
                pointers + [buffer.baseAddress!],
                sizes + [first.count],
                body
            )
        }
    }

    private func makeSampleBuffer(avccData: [UInt8], sps: [UInt8]? = nil, pps: [UInt8]? = nil, isKeyFrame: Bool) -> SampleBufferHolder {
        let sourceData = Data(avccData)

        guard let blockBuffer = sourceData.withUnsafeBytes({ ptr -> CMBlockBuffer? in
            var bb: CMBlockBuffer?
            CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: nil,
                blockLength: avccData.count,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: avccData.count,
                flags: CMBlockBufferFlags(),
                blockBufferOut: &bb
            )
            guard let b = bb else { return nil }
            CMBlockBufferReplaceDataBytes(
                with: ptr.baseAddress!,
                blockBuffer: b,
                offsetIntoDestination: 0,
                dataLength: avccData.count
            )
            return b
        }) else {
            XCTFail("Failed to create CMBlockBuffer")
            return SampleBufferHolder(sampleBuffer: dummySampleBuffer(), formatDescription: nil, sourceData: sourceData)
        }

        return createSampleBuffer(blockBuffer: blockBuffer, sps: sps, pps: pps, isKeyFrame: isKeyFrame, sourceData: sourceData)
    }

    private func createSampleBuffer(blockBuffer: CMBlockBuffer, sps: [UInt8]? = nil, pps: [UInt8]? = nil, isKeyFrame: Bool, sourceData: Data) -> SampleBufferHolder {
        let fd = isKeyFrame ? createH264FormatDescription(sps: sps, pps: pps) : createH264FormatDescription()
        guard let formatDesc = fd else {
            XCTFail("Failed to create format description")
            return SampleBufferHolder(sampleBuffer: dummySampleBuffer(), formatDescription: nil, sourceData: sourceData)
        }

        var sampleBuffer: CMSampleBuffer?
        CMSampleBufferCreate(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: formatDesc,
            sampleCount: 1,
            sampleTimingEntryCount: 0,
            sampleTimingArray: nil,
            sampleSizeEntryCount: 0,
            sampleSizeArray: nil,
            sampleBufferOut: &sampleBuffer
        )

        guard let sb = sampleBuffer else {
            XCTFail("Failed to create CMSampleBuffer")
            return SampleBufferHolder(sampleBuffer: dummySampleBuffer(), formatDescription: formatDesc, sourceData: sourceData)
        }

        return SampleBufferHolder(sampleBuffer: sb, formatDescription: formatDesc, sourceData: sourceData)
    }

    private func dummySampleBuffer() -> CMSampleBuffer {
        var sb: CMSampleBuffer?
        CMSampleBufferCreate(
            allocator: kCFAllocatorDefault,
            dataBuffer: nil,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: nil,
            sampleCount: 0,
            sampleTimingEntryCount: 0,
            sampleTimingArray: nil,
            sampleSizeEntryCount: 0,
            sampleSizeArray: nil,
            sampleBufferOut: &sb
        )
        return sb!
    }

    private func makeEncodedFrame(avccData: [UInt8], sps: [UInt8]? = nil, pps: [UInt8]? = nil, frameSeq: UInt32 = 1, timestampUs: UInt64 = 1_000_000, isKeyFrame: Bool) -> (frame: EncodedFrame, holder: SampleBufferHolder) {
        let holder = makeSampleBuffer(avccData: avccData, sps: sps, pps: pps, isKeyFrame: isKeyFrame)
        let encoded = EncodedFrame(frameSeq: frameSeq, captureTimestampUs: timestampUs, sampleBuffer: holder.sampleBuffer, isKeyFrame: isKeyFrame)
        return (encoded, holder)
    }

    // MARK: - RTP parsing

    private func parseRTPHeader(_ packet: Data) -> (version: UInt8, padding: Bool, hasExtension: Bool, cc: UInt8, payloadType: UInt8, sequenceNumber: UInt16, timestamp: UInt32, ssrc: UInt32) {
        precondition(packet.count >= 12)
        let b0 = UInt8(packet[0])
        let version = (b0 >> 6) & 0x03
        let padding = (b0 & 0x20) != 0
        let hasExtension = (b0 & 0x10) != 0
        let cc = b0 & 0x0F
        let pt = UInt8(packet[1]) & 0x7F
        let seq = UInt16(packet[2]) << 8 | UInt16(packet[3])
        let ts = UInt32(packet[4]) << 24 | UInt32(packet[5]) << 16 | UInt32(packet[6]) << 8 | UInt32(packet[7])
        let ssrc = UInt32(packet[8]) << 24 | UInt32(packet[9]) << 16 | UInt32(packet[10]) << 8 | UInt32(packet[11])
        return (version, padding, hasExtension, cc, pt, seq, ts, ssrc)
    }

    /// Parses a real RFC 5285 §4.3 two-byte-header extension block: `0x1000`
    /// profile + 32-bit-word length, then a single two-byte element header
    /// (ID, length-in-bytes) followed by the 100-byte pose payload - independent
    /// of H264RTPPacketizer's own implementation, so this actually catches
    /// wire-format bugs instead of just mirroring them.
    private func parseRTPExtension(_ packet: Data) -> (
        frameSeq: UInt32, timestampUs: UInt64, transform: [Float32],
        fx: Float32, fy: Float32, cx: Float32, cy: Float32,
        imageWidth: Float32, imageHeight: Float32
    )? {
        guard packet.count >= Self.payloadStartOffset else { return nil }
        guard packet[12] == 0x10, packet[13] == 0x00 else { return nil }
        let length = UInt16(packet[14]) << 8 | UInt16(packet[15])
        guard length == 26 else { return nil }

        let elementID = packet[16]
        let elementLength = Int(packet[17])
        guard elementID == 1, elementLength == 100 else { return nil }

        var offset = 18
        func readU32() -> UInt32 {
            let v = UInt32(packet[offset]) << 24 | UInt32(packet[offset + 1]) << 16
                | UInt32(packet[offset + 2]) << 8 | UInt32(packet[offset + 3])
            offset += 4
            return v
        }
        func readU64() -> UInt64 {
            var v: UInt64 = 0
            for i in 0..<8 { v = (v << 8) | UInt64(packet[offset + i]) }
            offset += 8
            return v
        }
        func readF32() -> Float32 {
            Float32(bitPattern: readU32())
        }

        let frameSeq = readU32()
        let timestampUs = readU64()
        var transform = [Float32]()
        for _ in 0..<16 { transform.append(readF32()) }
        let fx = readF32()
        let fy = readF32()
        let cx = readF32()
        let cy = readF32()
        let imageWidth = readF32()
        let imageHeight = readF32()

        return (frameSeq, timestampUs, transform, fx, fy, cx, cy, imageWidth, imageHeight)
    }

    private func rtpPayload(from packet: Data) -> Data {
        return Data(packet[Self.payloadStartOffset...])
    }

    // MARK: - Tests

    func testSingleNALUnitPacketization() {
        let packetizer = H264RTPPacketizer()
        let nalData: [UInt8] = [0x65, 0x00, 0x01, 0x02, 0x03]
        let avcc = Self.avccLengthPrefix(for: nalData)
        let (frame, holder) = makeEncodedFrame(avccData: avcc, isKeyFrame: false)
        _ = holder

        let packets = packetizer.packetize(frame, pose: nil)
        XCTAssertEqual(packets.count, 1)

        let header = parseRTPHeader(packets[0])
        XCTAssertEqual(header.version, 2)
        XCTAssertFalse(header.padding)
        XCTAssertTrue(header.hasExtension)
        XCTAssertEqual(header.cc, 0)
        XCTAssertEqual(header.payloadType, 96)
        XCTAssertEqual(header.ssrc, 0x4D494B31)

        let ext = parseRTPExtension(packets[0])
        XCTAssertEqual(ext?.frameSeq, 1)
        XCTAssertEqual(ext?.timestampUs, 1_000_000)

        XCTAssertEqual(rtpPayload(from: packets[0]), Data(nalData))
    }

    func testSingleNALUnitMarkerBit() {
        let packetizer = H264RTPPacketizer()
        let nalData: [UInt8] = [0x01, 0x02, 0x03]
        let avcc = Self.avccLengthPrefix(for: nalData)
        let (frame, holder) = makeEncodedFrame(avccData: avcc, isKeyFrame: false)
        _ = holder

        let packets = packetizer.packetize(frame, pose: nil)
        XCTAssertEqual(packets.count, 1)
        XCTAssertTrue((packets[0][1] & 0x80) != 0, "Marker bit must be set")
    }

    func testMultipleNALUnitsMarkerBit() {
        let packetizer = H264RTPPacketizer()
        let nal1: [UInt8] = [0x05, 0x01]
        let nal2: [UInt8] = [0x06, 0x02]
        let avcc = Self.avccLengthPrefix(for: nal1) + Self.avccLengthPrefix(for: nal2)
        let (frame, holder) = makeEncodedFrame(avccData: avcc, isKeyFrame: false)
        _ = holder

        let packets = packetizer.packetize(frame, pose: nil)
        XCTAssertEqual(packets.count, 2)
        XCTAssertFalse((packets[0][1] & 0x80) != 0)
        XCTAssertTrue((packets[1][1] & 0x80) != 0)
    }

    func testSequenceNumberIncrement() {
        let packetizer = H264RTPPacketizer()
        let nalData: [UInt8] = [0x01, 0x02]
        let avcc = Self.avccLengthPrefix(for: nalData)

        var seqNumbers: [UInt16] = []
        for i in 0..<3 {
            let (frame, holder) = makeEncodedFrame(avccData: avcc, frameSeq: UInt32(i), timestampUs: UInt64(i) * 1_000_000, isKeyFrame: false)
            _ = holder
            let packets = packetizer.packetize(frame, pose: nil)
            seqNumbers.append(parseRTPHeader(packets[0]).sequenceNumber)
        }
        for i in 1..<seqNumbers.count {
            XCTAssertEqual(seqNumbers[i], seqNumbers[i - 1] &+ 1)
        }
    }

    func testRTPTimestampScaling() {
        let packetizer = H264RTPPacketizer()
        let nalData: [UInt8] = [0x01]
        let avcc = Self.avccLengthPrefix(for: nalData)
        let (frame, holder) = makeEncodedFrame(avccData: avcc, frameSeq: 42, timestampUs: 1_000_000, isKeyFrame: false)
        _ = holder

        let packets = packetizer.packetize(frame, pose: nil)
        XCTAssertEqual(parseRTPHeader(packets[0]).timestamp, 90_000_000)
    }

    func testHeaderExtensionValues() {
        let packetizer = H264RTPPacketizer()
        let nalData: [UInt8] = [0x01]
        let avcc = Self.avccLengthPrefix(for: nalData)
        let (frame, holder) = makeEncodedFrame(avccData: avcc, frameSeq: 0xDEAD_BEEF, timestampUs: 0x1234_5678_9ABC_DEF0, isKeyFrame: false)
        _ = holder

        let packets = packetizer.packetize(frame, pose: nil)
        let ext = parseRTPExtension(packets[0])
        XCTAssertEqual(ext?.frameSeq, 0xDEAD_BEEF)
        XCTAssertEqual(ext?.timestampUs, 0x1234_5678_9ABC_DEF0)
    }

    /// Cross-repo byte-exactness check (Phase 4 of the pose-in-RTP migration):
    /// must produce the exact same 100-byte pose payload that MikanXR's
    /// `arkit_wire_protocol_test_swift_pose_in_rtp_crosscheck` asserts against.
    /// The literal below was generated by MikanXR's own
    /// `writeARKitPoseInRTPPayload()` (not hand-computed - IEEE-754 float byte
    /// patterns are exactly the kind of thing that's easy to get subtly wrong by
    /// hand) and copied verbatim into both tests. If either side's row/col
    /// transpose or endianness logic disagrees, one of the two tests fails.
    func testPoseInRTPPayloadCrossCheckFixture() {
        let packetizer = H264RTPPacketizer()
        let nalData: [UInt8] = [0x01]
        let avcc = Self.avccLengthPrefix(for: nalData)
        let (frame, holder) = makeEncodedFrame(avccData: avcc, frameSeq: 777, timestampUs: 123456789, isKeyFrame: false)
        _ = holder

        // Row-major camera-to-world translation of (10, 20, 30), identity
        // rotation - chosen specifically so the row/col transpose is trivially
        // eyeballable (translation values land in the last column of each row)
        // rather than needing a non-trivial matrix to catch a transpose bug.
        // simd_float4x4's memberwise column initializer: columns.N[row] is the
        // mathematical element at [row, col=N].
        let transform = simd_float4x4(
            SIMD4<Float>(1, 0, 0, 0),
            SIMD4<Float>(0, 1, 0, 0),
            SIMD4<Float>(0, 0, 1, 0),
            SIMD4<Float>(10, 20, 30, 1)
        )
        let intrinsics = simd_float3x3(
            SIMD3<Float>(1000, 0, 0),
            SIMD3<Float>(0, 1000, 0),
            SIMD3<Float>(640, 360, 1)
        )
        let pose = RTPPose(transform: transform, intrinsics: intrinsics, imageResolution: CGSize(width: 1280, height: 720))

        let packets = packetizer.packetize(frame, pose: pose)
        XCTAssertEqual(packets.count, 1)

        let posePayload = Array(packets[0][18..<118])
        let expectedBytes: [UInt8] = [
            0x00, 0x00, 0x03, 0x09, 0x00, 0x00, 0x00, 0x00,
            0x07, 0x5B, 0xCD, 0x15, 0x3F, 0x80, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x41, 0x20, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x3F, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x41, 0xA0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00, 0x3F, 0x80, 0x00, 0x00,
            0x41, 0xF0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x3F, 0x80, 0x00, 0x00, 0x44, 0x7A, 0x00, 0x00,
            0x44, 0x7A, 0x00, 0x00, 0x44, 0x20, 0x00, 0x00,
            0x43, 0xB4, 0x00, 0x00, 0x44, 0xA0, 0x00, 0x00,
            0x44, 0x34, 0x00, 0x00,
        ]
        XCTAssertEqual(posePayload, expectedBytes)

        // Cross-check via the independent parser too, not just the raw bytes.
        let ext = parseRTPExtension(packets[0])
        XCTAssertEqual(ext?.frameSeq, 777)
        XCTAssertEqual(ext?.timestampUs, 123456789)
        XCTAssertEqual(ext?.transform, [1, 0, 0, 10, 0, 1, 0, 20, 0, 0, 1, 30, 0, 0, 0, 1])
        XCTAssertEqual(ext?.fx, 1000)
        XCTAssertEqual(ext?.fy, 1000)
        XCTAssertEqual(ext?.cx, 640)
        XCTAssertEqual(ext?.cy, 360)
        XCTAssertEqual(ext?.imageWidth, 1280)
        XCTAssertEqual(ext?.imageHeight, 720)
    }

    func testMissingPoseProducesZeroedPayloadNotSmallerExtension() {
        let packetizer = H264RTPPacketizer()
        let nalData: [UInt8] = [0x01]
        let avcc = Self.avccLengthPrefix(for: nalData)
        let (frame, holder) = makeEncodedFrame(avccData: avcc, frameSeq: 5, timestampUs: 9, isKeyFrame: false)
        _ = holder

        let packets = packetizer.packetize(frame, pose: nil)
        XCTAssertEqual(packets.count, 1)
        // Extension must still be the full 108 bytes even with no pose supplied.
        XCTAssertEqual(rtpPayload(from: packets[0]).first, nalData.first)
        let ext = parseRTPExtension(packets[0])
        XCTAssertEqual(ext?.frameSeq, 5)
        XCTAssertEqual(ext?.timestampUs, 9)
        XCTAssertEqual(ext?.transform, [Float32](repeating: 0, count: 16))
        XCTAssertEqual(ext?.fx, 0)
        XCTAssertEqual(ext?.imageWidth, 0)
    }

    func testFUAFragmentation() {
        // maxPayloadSize must comfortably exceed rtpHeaderSize+extensionSize
        // (120) for FU-A fragmentation to be able to carry any payload bytes at
        // all - see H264RTPPacketizer's own fragSize computation.
        let packetizer = H264RTPPacketizer(maxPayloadSize: 200)
        var nalData = [UInt8]()
        nalData.append(0x65)
        nalData.append(contentsOf: [UInt8](repeating: 0xAB, count: 200))
        let avcc = Self.avccLengthPrefix(for: nalData)
        let (frame, holder) = makeEncodedFrame(avccData: avcc, isKeyFrame: false)
        _ = holder

        let packets = packetizer.packetize(frame, pose: nil)
        XCTAssertGreaterThan(packets.count, 1)

        var reassembled = [UInt8]()
        for (index, packet) in packets.enumerated() {
            let header = parseRTPHeader(packet)
            XCTAssertEqual(header.version, 2)
            XCTAssertTrue(header.hasExtension)
            let ext = parseRTPExtension(packet)
            XCTAssertEqual(ext?.frameSeq, 1)
            XCTAssertEqual(ext?.timestampUs, 1_000_000)

            let fuIndicator = packet[Self.payloadStartOffset]
            let fuHeader = packet[Self.payloadStartOffset + 1]
            XCTAssertEqual(fuIndicator, 0x7C)
            XCTAssertEqual(fuHeader & 0x1F, 5)

            let startBit = (fuHeader & 0x80) != 0
            let endBit = (fuHeader & 0x40) != 0
            if index == 0 { XCTAssertTrue(startBit) } else { XCTAssertFalse(startBit) }
            if index == packets.count - 1 {
                XCTAssertTrue(endBit)
                XCTAssertTrue((packet[1] & 0x80) != 0)
            } else {
                XCTAssertFalse(endBit)
                XCTAssertFalse((packet[1] & 0x80) != 0)
            }

            reassembled.append(contentsOf: packet[(Self.payloadStartOffset + 2)..<packet.count])
        }
        XCTAssertEqual(reassembled, Array(nalData.dropFirst()))
    }

    func testFUAFragmentationNonIDR() {
        let packetizer = H264RTPPacketizer(maxPayloadSize: 150)
        var nalData = [UInt8]()
        nalData.append(0x41)
        nalData.append(contentsOf: [UInt8](repeating: 0xCD, count: 100))
        let avcc = Self.avccLengthPrefix(for: nalData)
        let (frame, holder) = makeEncodedFrame(avccData: avcc, isKeyFrame: false)
        _ = holder

        let packets = packetizer.packetize(frame, pose: nil)
        XCTAssertGreaterThan(packets.count, 1)
        XCTAssertEqual(packets[0][Self.payloadStartOffset], 0x5C)
        XCTAssertEqual(packets[0][Self.payloadStartOffset + 1] & 0x1F, 1)
    }

    func testKeyframePrependsSPSPPS() {
        let packetizer = H264RTPPacketizer()
        let idrData: [UInt8] = [0x65, 0x00, 0x01, 0x02]
        let avcc = Self.avccLengthPrefix(for: idrData)
        let (frame, holder) = makeEncodedFrame(avccData: avcc, sps: Self.testSPS, pps: Self.testPPS, isKeyFrame: true)
        _ = holder

        let packets = packetizer.packetize(frame, pose: nil)
        XCTAssertEqual(packets.count, 3)

        // The SPS is rewritten on the way out to declare no frame reordering
        // (see H264SPSRewriter), so it is checked by NAL type rather than by
        // bytes. H264SPSRewriterTests covers what the rewrite preserves.
        let emittedSPS = rtpPayload(from: packets[0])
        XCTAssertEqual(emittedSPS.first.map { $0 & 0x1F }, 7)
        XCTAssertEqual(rtpPayload(from: packets[1]), Data(Self.testPPS))
        XCTAssertEqual(rtpPayload(from: packets[2]), Data(idrData))

        XCTAssertFalse((packets[0][1] & 0x80) != 0)
        XCTAssertFalse((packets[1][1] & 0x80) != 0)
        XCTAssertTrue((packets[2][1] & 0x80) != 0)

        for packet in packets {
            let ext = parseRTPExtension(packet)
            XCTAssertEqual(ext?.frameSeq, 1)
            XCTAssertEqual(ext?.timestampUs, 1_000_000)
        }
    }

    func testNonKeyframeNoSPSPPS() {
        let packetizer = H264RTPPacketizer()
        let nalData: [UInt8] = [0x41, 0x01, 0x02]
        let avcc = Self.avccLengthPrefix(for: nalData)
        let (frame, holder) = makeEncodedFrame(avccData: avcc, sps: Self.testSPS, pps: Self.testPPS, isKeyFrame: false)
        _ = holder

        let packets = packetizer.packetize(frame, pose: nil)
        XCTAssertEqual(packets.count, 1)
        XCTAssertEqual(rtpPayload(from: packets[0]), Data(nalData))
    }

    func testPacketSizeWithinMTU() {
        let packetizer = H264RTPPacketizer()
        // Largest NAL that still fits in a single datagram within the MTU:
        // MaxUDPPayloadSize minus the 12-byte RTP header and 108-byte extension.
        let rtpOverhead = Self.rtpHeaderSize + Self.extensionSize
        let maxSingleNAL = MaxUDPPayloadSize - rtpOverhead
        var nalData = [UInt8]()
        nalData.append(0x01)
        nalData.append(contentsOf: [UInt8](repeating: 0xFF, count: maxSingleNAL - 1))
        let avcc = Self.avccLengthPrefix(for: nalData)
        let (frame, holder) = makeEncodedFrame(avccData: avcc, isKeyFrame: false)
        _ = holder

        let packets = packetizer.packetize(frame, pose: nil)
        XCTAssertEqual(packets.count, 1)
        for packet in packets {
            XCTAssertLessThanOrEqual(packet.count, 1200)
        }
    }

    func testLargeNALFragmentCount() {
        let maxPayload = 1200
        let packetizer = H264RTPPacketizer(maxPayloadSize: maxPayload)
        let payloadSize = 5000
        var nalData = [UInt8]()
        nalData.append(0x65)
        nalData.append(contentsOf: [UInt8](repeating: 0xAA, count: payloadSize))
        let avcc = Self.avccLengthPrefix(for: nalData)
        let (frame, holder) = makeEncodedFrame(avccData: avcc, isKeyFrame: false)
        _ = holder

        let packets = packetizer.packetize(frame, pose: nil)
        // Mirrors H264RTPPacketizer's own fragSize formula: maxPayload minus the
        // RTP header, the extension, and the two FU-A bytes (indicator+header).
        let fragSize = maxPayload - Self.rtpHeaderSize - Self.extensionSize - 2
        let expectedFragments = (payloadSize + fragSize - 1) / fragSize
        XCTAssertEqual(packets.count, expectedFragments)
        for packet in packets {
            XCTAssertLessThanOrEqual(packet.count, maxPayload)
        }
    }

    /// Explicitly asserts no packet exceeds the configured MTU budget across
    /// both single-NAL and FU-A modes, with a real (non-nil) pose attached -
    /// the fixed 108-byte extension is the dominant new source of overhead this
    /// phase introduces, so this is the one test guaranteed to catch a budget
    /// miscalculation regardless of which code path produced the packet.
    func testNoPacketExceedsMaxUDPPayloadSizeWithRealPose() {
        let packetizer = H264RTPPacketizer()
        let pose = RTPPose(
            transform: simd_float4x4(1),
            intrinsics: simd_float3x3(1),
            imageResolution: CGSize(width: 1920, height: 1080)
        )

        let smallNAL: [UInt8] = [0x01, 0x02, 0x03]
        let smallAVCC = Self.avccLengthPrefix(for: smallNAL)
        let (smallFrame, smallHolder) = makeEncodedFrame(avccData: smallAVCC, isKeyFrame: false)
        _ = smallHolder
        for packet in packetizer.packetize(smallFrame, pose: pose) {
            XCTAssertLessThanOrEqual(packet.count, MaxUDPPayloadSize)
        }

        var largeNAL = [UInt8]()
        largeNAL.append(0x65)
        largeNAL.append(contentsOf: [UInt8](repeating: 0xAA, count: 5000))
        let largeAVCC = Self.avccLengthPrefix(for: largeNAL)
        let (largeFrame, largeHolder) = makeEncodedFrame(avccData: largeAVCC, isKeyFrame: false)
        _ = largeHolder
        for packet in packetizer.packetize(largeFrame, pose: pose) {
            XCTAssertLessThanOrEqual(packet.count, MaxUDPPayloadSize)
        }
    }

    func testEmptyNALUnit() {
        let packetizer = H264RTPPacketizer()
        let nalData: [UInt8] = [0x06]
        let avcc = Self.avccLengthPrefix(for: nalData)
        let (frame, holder) = makeEncodedFrame(avccData: avcc, isKeyFrame: false)
        _ = holder

        let packets = packetizer.packetize(frame, pose: nil)
        XCTAssertEqual(packets.count, 1)
        XCTAssertEqual(rtpPayload(from: packets[0]), Data([0x06]))
    }

    func testCustomSSRC() {
        let packetizer = H264RTPPacketizer(ssrc: 0xCAFEBABE)
        let nalData: [UInt8] = [0x01]
        let avcc = Self.avccLengthPrefix(for: nalData)
        let (frame, holder) = makeEncodedFrame(avccData: avcc, isKeyFrame: false)
        _ = holder

        let packets = packetizer.packetize(frame, pose: nil)
        XCTAssertEqual(parseRTPHeader(packets[0]).ssrc, 0xCAFEBABE)
    }

    func testMultipleFramesDifferentSeq() {
        let packetizer = H264RTPPacketizer()
        let nalData: [UInt8] = [0x01]
        let avcc = Self.avccLengthPrefix(for: nalData)

        var allExt: [(UInt32, UInt64)] = []
        for i in 0..<5 {
            let (frame, holder) = makeEncodedFrame(avccData: avcc, frameSeq: UInt32(100 + i), timestampUs: UInt64(1_000_000 * (100 + i)), isKeyFrame: false)
            _ = holder
            let packets = packetizer.packetize(frame, pose: nil)
            let ext = parseRTPExtension(packets[0])!
            allExt.append((ext.frameSeq, ext.timestampUs))
        }

        for i in 0..<5 {
            XCTAssertEqual(allExt[i].0, UInt32(100 + i))
            XCTAssertEqual(allExt[i].1, UInt64(1_000_000 * (100 + i)))
        }
    }
}

private struct SampleBufferHolder {
    let sampleBuffer: CMSampleBuffer
    let formatDescription: CMFormatDescription?
    let sourceData: Data // Keep the source data alive for the block buffer's lifetime
}
